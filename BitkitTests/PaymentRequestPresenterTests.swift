@testable import Bitkit
import XCTest

@MainActor
final class PaymentRequestPresenterTests: XCTestCase {
    func testOnlyTheWalletsFirstOpenSinceLaunchPresents() {
        let presenter = PaymentRequestPresenter()

        XCTAssertTrue(presenter.isFirstWalletOpen())
        XCTAssertFalse(presenter.isFirstWalletOpen(), "A later open presents nothing")
        presenter.reset()
        XCTAssertFalse(presenter.isFirstWalletOpen(), "A sign-out's reset keeps the launch's first open used")
    }
}

final class PaymentRequestUsdtEnablingTests: XCTestCase {
    private final class Steps: @unchecked Sendable {
        private let lock = NSLock()
        private var _entries: [String] = []

        var entries: [String] {
            lock.withLock { _entries }
        }

        func record(_ entry: String) {
            lock.withLock { _entries.append(entry) }
        }
    }

    func testEnablingWaitsForTheReopenedWalletAndTheBalanceBeforeItReturns() async {
        let steps = Steps()
        let (reopenEntered, entered) = AsyncStream.makeStream(of: Void.self)
        let (reopenRelease, release) = AsyncStream.makeStream(of: Void.self)

        let enabling = Task {
            await PaymentRequestUsdtEnabling.enable(
                setEnabled: { steps.record("enable") },
                reopenWallet: {
                    steps.record("reopen")
                    entered.yield()
                    for await _ in reopenRelease {}
                },
                refreshBalance: { steps.record("refresh") }
            )
            steps.record("done")
        }
        for await _ in reopenEntered {
            break
        }
        XCTAssertEqual(steps.entries, ["enable", "reopen"])

        release.finish()
        await enabling.value

        XCTAssertEqual(steps.entries, ["enable", "reopen", "refresh", "done"])
    }
}
