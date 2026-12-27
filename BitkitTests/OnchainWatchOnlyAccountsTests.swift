@testable import Bitkit
import BitkitCore
import XCTest

/// The tracked watch-only accounts in the bitkit-core wallet.
@MainActor
final class OnchainWatchOnlyAccountsTests: XCTestCase {
    private let wallet = FakeAccountWallet()
    private var added = 0

    private var accounts: OnchainWatchOnlyAccounts {
        OnchainWatchOnlyAccounts(wallet: wallet, onAdded: { [weak self] in self?.added += 1 })
    }

    private func record(
        _ index: UInt32, wallet: Int = 0, type: String = "nativeSegwit", tracked: Bool = true, state: Bitkit.WatchOnlyAccountSetupState = .active
    ) -> Bitkit.WatchOnlyAccountRecord {
        Bitkit.WatchOnlyAccountRecord(
            id: UUID(), walletIndex: wallet, accountIndex: index, addressType: type, xpub: "xpub-\(index)", requestFingerprint: "",
            createdAt: 0, name: "", isTrackingEnabled: tracked, setupState: state
        )
    }

    private func set(_ index: UInt32, _ enabled: Bool) async throws {
        try await accounts.setWatchOnlyAccountTracking(accountIndex: index, addressType: .nativeSegwit, xpub: "xpub-\(index)", enabled: enabled)
    }

    func testAnAccountIsLoadedOnceWithTheAddressesThatAreHandedOutUnasked() async throws {
        try await set(1, true)
        try await set(1, true)
        XCTAssertEqual(wallet.calls, ["add 1 xpub-1 to 999"])
        XCTAssertEqual(added, 1)
        try await set(1, false)
        try await set(1, false)
        XCTAssertEqual(wallet.calls, ["add 1 xpub-1 to 999", "remove 1"])
    }

    func testWithoutAnOpenWalletOnlyTheRecordChanges() async throws {
        wallet.openWalletIndex = nil
        try await set(1, true)
        try await set(1, false)
        XCTAssertEqual(wallet.calls, [])
    }

    func testAnAccountThatFailsHalfwayIsNotLeftBehind() async {
        wallet.failing = [1]
        do {
            try await set(1, true)
            XCTFail("Loaded")
        } catch {
            XCTAssertTrue(error is OnchainWalletError)
        }
        XCTAssertEqual(wallet.calls, ["add 1 xpub-1 to 999", "remove 1"])
        XCTAssertEqual(added, 0)
    }

    func testAReconcileLoadsWhatIsTrackedAndUnloadsOnlyWhatItManages() async throws {
        wallet.loaded = [0, 1, 2, 9].map { OnchainAccount(addressType: .nativeSegwit, accountIndex: $0) }
        let tracked = [record(2), record(3), record(4, state: .authorizing)]
        let others = [record(1, tracked: false), record(5, wallet: 1), record(6, state: .pendingDelivery)]
        try await accounts.reconcileWatchOnlyAccountTracking(records: tracked + others, managedRecords: tracked + others)
        XCTAssertEqual(wallet.calls, ["remove 1", "add 3 xpub-3 to 999", "add 4 xpub-4 to 999"])
        XCTAssertEqual(wallet.loaded.map(\.accountIndex), [0, 2, 9, 3, 4])
        XCTAssertEqual(added, 1)
    }

    func testAnAccountThatFailsKeepsNoOtherOutAndIsReported() async {
        wallet.failing = [2]
        let records = [record(1, type: "unknown"), record(2), record(3)]
        do {
            try await accounts.reconcileWatchOnlyAccountTracking(records: records, managedRecords: records)
            XCTFail("A failure was not told")
        } catch {
            XCTAssertEqual(error as? Bitkit.WatchOnlyAccountError, .invalidExtendedPublicKey)
        }
        XCTAssertEqual(wallet.loaded.map(\.accountIndex), [3])
        XCTAssertEqual(added, 1)
    }

    func testAnAccountThatCannotBeUnloadedKeepsNoOtherOutAndIsReported() async {
        wallet.loaded = [1, 2].map { OnchainAccount(addressType: .nativeSegwit, accountIndex: $0) }
        wallet.staying = [1]
        do {
            try await accounts.reconcileWatchOnlyAccountTracking(records: [record(3)], managedRecords: [record(1), record(2), record(3)])
            XCTFail("A failure was not told")
        } catch {
            XCTAssertTrue(error is OnchainWalletError)
        }
        XCTAssertEqual(wallet.loaded.map(\.accountIndex), [1, 3])
    }

    /// The caller forgets the accounts to unload once this returned.
    func testAReconcileWithoutAnOpenWalletFails() async {
        wallet.openWalletIndex = nil
        do {
            try await accounts.reconcileWatchOnlyAccountTracking(records: [], managedRecords: [record(1)])
            XCTFail("Nothing was unloaded")
        } catch {
            XCTAssertTrue(error is OnchainWalletNotOpen)
        }
    }

    /// Nothing sets the tracker before the app switches.
    func testTheManagerLoadsAccountsIntoTheNodeUntilItIsToldOtherwise() {
        XCTAssertTrue(Bitkit.WatchOnlyAccountManager.shared.tracker is Bitkit.LightningService)
    }
}

private final class FakeAccountWallet: OnchainWatchOnlyWallet, @unchecked Sendable {
    var openWalletIndex: Int? = 0
    var loaded: [OnchainAccount] = []
    /// Loads and then fails, as when the store cannot write what it revealed.
    var failing: Set<UInt32> = []
    /// Cannot be removed.
    var staying: Set<UInt32> = []
    private(set) var calls: [String] = []

    func accounts() async throws -> [OnchainAccount] {
        loaded
    }

    func addAccount(_ account: OnchainAccount, xpub: String, revealToIndex: UInt32?) async throws {
        calls.append("add \(account.accountIndex) \(xpub) to \(revealToIndex ?? 0)")
        loaded.append(account)
        if failing.contains(account.accountIndex) {
            throw OnchainWalletError.Persistence(reason: "")
        }
    }

    func removeAccount(_ account: OnchainAccount) async throws {
        calls.append("remove \(account.accountIndex)")
        if staying.contains(account.accountIndex) {
            throw OnchainWalletError.Persistence(reason: "")
        }
        loaded.removeAll { $0 == account }
    }
}
