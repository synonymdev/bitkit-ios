@testable import Bitkit
import XCTest

final class OpenFileLimitTests: XCTestCase {
    private func limits() -> rlimit {
        var limits = rlimit()
        XCTAssertEqual(getrlimit(RLIMIT_NOFILE, &limits), 0)
        return limits
    }

    func testTheLimitForOpenFilesIsRaisedButNeverLowered() {
        var before = limits()
        defer { XCTAssertEqual(setrlimit(RLIMIT_NOFILE, &before), 0) }
        var few = before
        few.rlim_cur = 256
        XCTAssertEqual(setrlimit(RLIMIT_NOFILE, &few), 0)

        OpenFileLimit.raise()
        XCTAssertEqual(limits().rlim_cur, min(4096, before.rlim_max))

        OpenFileLimit.raise(to: 300)
        XCTAssertEqual(limits().rlim_cur, min(4096, before.rlim_max))
        XCTAssertEqual(limits().rlim_max, before.rlim_max)
    }

    func testNoMoreFilesAreAskedForThanIOSGives() {
        var before = limits()
        defer { XCTAssertEqual(setrlimit(RLIMIT_NOFILE, &before), 0) }
        var few = before
        few.rlim_cur = 256
        XCTAssertEqual(setrlimit(RLIMIT_NOFILE, &few), 0)

        OpenFileLimit.raise(to: .max)

        XCTAssertEqual(limits().rlim_cur, min(rlim_t(OPEN_MAX), before.rlim_max))
    }
}
