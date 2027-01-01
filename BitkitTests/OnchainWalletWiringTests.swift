@testable import Bitkit
import BitkitCore
import os
import XCTest

/// The screens follow the starter, and the wallet's events reach the view models that exist now.
@MainActor
final class OnchainWalletWiringTests: XCTestCase {
    fileprivate let wallet = WiredWallet()
    fileprivate let source = OnchainReadinessSource()
    fileprivate let calls = OSAllocatedUnfairLock<[String]>(initialState: [])

    fileprivate func makeWiring(defaults: UserDefaults) -> OnchainWalletWiring {
        let starter = OnchainWalletStarter(wallet: wallet, environment: OnchainWalletStarterEnvironment(
            allowsWork: { true },
            addressTypes: { (.nativeSegwit, [.nativeSegwit]) },
            reconcileAccounts: {},
            now: { Date(timeIntervalSince1970: 1_700_000_000) },
            sleep: { _ in try await Task.sleep(for: .seconds(600)) }
        ))
        return OnchainWalletWiring(
            starter: starter, source: source, defaults: defaults, tellShown: { _, sats in sats / 2 },
            makeRouter: { OnchainEffectsRouter(actions: $0, sleep: { _ in await Task.yield() }) }
        )
    }

    fileprivate func actions(_ name: String) -> OnchainEffectsRouter.Actions {
        let calls = calls
        let add: @Sendable (String) -> Void = { call in calls.withLock { $0.append("\(name) \(call)") } }
        return OnchainEffectsRouter.Actions(
            settle: { _ in add("settle") }, refreshBalance: { add("balance") }, refreshReceiveAddress: { _ in },
            replacePaidContactAddresses: { _ in }, replaceUsedContactAddresses: {}, reconcilePaykit: {}, notice: { add("notice \($0)") }
        )
    }

    private func settle() async {
        for _ in 0 ..< 400 {
            await Task.yield()
        }
        try? await Task.sleep(for: .milliseconds(20))
    }

    /// The router collects what comes in for a moment before it acts.
    fileprivate func waitForCall(_ call: String) async {
        for _ in 0 ..< 500 where !calls.withLock({ $0.contains(call) }) {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func testTheScreensFollowTheWalletAndASyncReachesTheViewModelsConnectedLast() async throws {
        let suite = "OnchainWalletWiringTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let wiring = makeWiring(defaults: defaults)
        wiring.connect(actions("old"))
        wiring.connect(actions("new"))
        XCTAssertEqual(source.current, OnchainReadiness())

        // Asked before the start, as by a screen at launch
        await source.requests.retry()
        XCTAssertEqual(wallet.calls, [])

        wiring.starter.start()
        wiring.starter.setInFront(true)
        await wiring.starter.ensureOpen()
        await settle()
        XCTAssertEqual(source.current, wiring.starter.readiness)
        XCTAssertNil(source.current.sendRefusal)
        XCTAssertEqual(wallet.calls.first, "effects", "The first open applies what an earlier run left")
        XCTAssertEqual(defaults.integer(forKey: "onchainLastSyncTime"), 1_700_000_000)
        await waitForCall("new settle")
        await waitForCall("new balance")
        let seen = calls.withLock { $0 }
        XCTAssertTrue(seen.contains("new settle") && seen.contains("new balance"), "\(seen)")
        XCTAssertFalse(seen.contains { $0.hasPrefix("old") }, "\(seen)")

        wallet.effects?.notice(.received(txid: "aa", sats: 5))
        await settle()
        XCTAssertEqual(calls.withLock { $0 }.filter { $0.contains("notice") }.count, 1)
        let told = await source.requests.tellShown("address", 10)
        XCTAssertEqual(told, 5)
        snapshotAppDefaultsDomain()
        XCTAssertFalse(source.requests.isTold("address"))
        XCTAssertEqual(OnchainShownAddresses.shared.tell(address: "address", sats: 5, listed: []), 5)
        XCTAssertTrue(source.requests.isTold("address"))

        wiring.starter.reset()
        XCTAssertEqual(source.current, OnchainReadiness())
        await source.requests.retry()
        await settle()
        XCTAssertTrue(source.current.isOpen, "Retry opens the wallet again")
        await wiring.starter.stop()
    }
}

/// The saved balance may be shown until the wallet can send.
extension OnchainWalletWiringTests {
    func testAWalletThatCanSendIsReadWithoutASyncThatEnds() async throws {
        let suite = "OnchainWalletWiringTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        wallet.syncError = OnchainWalletError.Timeout
        let wiring = makeWiring(defaults: defaults)
        wiring.connect(actions("new"))
        wiring.starter.start()
        wiring.starter.setInFront(true)
        await wiring.starter.ensureOpen()
        await waitForCall("new balance")
        let seen = calls.withLock { $0 }
        XCTAssertTrue(seen.contains("new balance") && seen.contains("new settle"), "\(seen)")
        XCTAssertNil(source.current.sendRefusal)
        XCTAssertNil(defaults.object(forKey: "onchainLastSyncTime"), "No sync ended")
        await wiring.starter.stop()
    }
}

private final class WiredWallet: OnchainStarterWallet, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [String] = []
    private var _effects: OnchainEventEffects?
    private var index: Int?

    var calls: [String] {
        lock.withLock { _calls }
    }

    var effects: OnchainEventEffects? {
        lock.withLock { _effects }
    }

    var openWalletIndex: Int? {
        lock.withLock { index }
    }

    func setEventEffects(_ effects: OnchainEventEffects) {
        lock.withLock {
            _effects = effects
            _calls.append("effects")
        }
    }

    func setSyncOwedHandler(_: @escaping @Sendable () -> Void) {}

    func open(walletIndex: Int) -> OnchainWalletOpenResult {
        lock.withLock {
            _calls.append("open")
            index = walletIndex
        }
        return OnchainWalletOpenResult()
    }

    func stop() {
        lock.withLock { index = nil }
    }

    func moveStoreAside(walletIndex _: Int) {}

    func facts() -> OnchainWalletFacts {
        OnchainWalletFacts(syncedOnce: true, completeOnce: true, scanOwed: false, importOwed: false, syncOwed: false)
    }

    var syncError: Error?

    func sync() throws {
        lock.withLock { _calls.append("sync") }
        if let syncError {
            throw syncError
        }
    }

    func runOwedScan() -> Bool {
        false
    }

    func importLdkIndexes(reread _: Bool) {}

    func waitForRunningImport() -> Bool {
        false
    }

    func applyReservations() {}
    func extendWatchOnlyLookAhead() {}
    func recordPaidIndexes() {}

    func serverUrl() -> String {
        "tcp://first:50001"
    }

    func addressBalanceSats(address _: String, electrumUrl _: String) -> UInt64 {
        0
    }

    func monitoredAddressTypes() -> [Bitkit.AddressType] {
        [.nativeSegwit]
    }

    func setPrimaryAddressType(_: Bitkit.AddressType) {}
    func addMonitoredAddressType(_: Bitkit.AddressType) {}
}
