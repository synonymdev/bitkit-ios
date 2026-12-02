@testable import Bitkit
import XCTest

@MainActor
final class ReceiveHardwareVerificationTests: XCTestCase {
    private typealias Request = ReceiveQr.HardwareVerificationRequest

    private enum Transition {
        case unchanged, replacedWallet, replacedAddress, leftHardwareTab, dismissedPrompt, cancelledTask
    }

    func testCurrentRequestRetriesItsOriginalAddressOrReportsTheReconnectFailure() async {
        await checkReconnect(after: .unchanged)
    }

    func testWalletOrAddressReplacementSuppressesLateReconnectResults() async {
        await checkReconnect(after: .replacedWallet)
        await checkReconnect(after: .replacedAddress)
    }

    func testLeavingTheHardwareTabSuppressesLateReconnectResults() async {
        await checkReconnect(after: .leftHardwareTab)
    }

    func testPromptDismissalOrTaskCancellationSuppressesLateReconnectResults() async {
        await checkReconnect(after: .dismissedPrompt)
        await checkReconnect(after: .cancelledTask)
    }

    private func checkReconnect(after transition: Transition) async {
        for throwsMismatch in [false, true] {
            let request = Request(walletId: "trezor:wallet", address: .init(address: "original", path: "0", addressType: .nativeSegwit))
            let session = HwEngagedSession()
            let gate = AsyncGate()
            let started = expectation(description: "Hardware reconnect started")
            var prompt: Request? = request
            var visible: Request? = request
            var retries: [Request] = []
            var failures: [Error] = []
            let work = Task {
                await request.resumeAfterReconnect(
                    using: session,
                    context: { (prompt: prompt, visible: visible) },
                    reconnect: {
                        started.fulfill()
                        await gate.wait()
                        if throwsMismatch {
                            throw HwPassphraseError.mismatch
                        }
                    },
                    retry: {
                        XCTAssertTrue(session.isWorking)
                        retries.append($0)
                    },
                    onFailure: {
                        XCTAssertFalse(session.isWorking)
                        failures.append($0)
                    }
                )
            }
            await fulfillment(of: [started], timeout: 2)

            switch transition {
            case .unchanged:
                break
            case .replacedWallet:
                visible = Request(walletId: "trezor:other", address: request.address)
            case .replacedAddress:
                visible = Request(walletId: request.walletId, address: .init(address: "replacement", path: "1", addressType: .nativeSegwit))
            case .leftHardwareTab:
                visible = nil
            case .dismissedPrompt:
                prompt = nil
            case .cancelledTask:
                work.cancel()
            }
            gate.open()
            await work.value

            let description = "\(transition), mismatch: \(throwsMismatch)"
            XCTAssertEqual(retries, transition == .unchanged && !throwsMismatch ? [request] : [], description)
            XCTAssertEqual(failures.count, transition == .unchanged && throwsMismatch ? 1 : 0, description)
            if transition == .unchanged, throwsMismatch {
                XCTAssertEqual(failures.first as? HwPassphraseError, .mismatch)
            }
            XCTAssertFalse(session.isWorking)
        }
    }
}
