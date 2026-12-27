import XCTest

@MainActor
extension XCTestCase {
    /// Waits until `condition` holds, failing the test at the caller's line if it does not within `timeout`, so a test cannot
    /// go on to pass without the state it waited for. The condition may await, to read state an actor or a fake holds. A look
    /// uses up a second of `timeout` at most, as a slow test machine can stand still for longer than all of it.
    func eventually(
        _ description: @autoclosure () -> String = "the condition holds",
        timeout: Duration = .seconds(5),
        pollEvery interval: Duration = .milliseconds(10),
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () async -> Bool
    ) async {
        let clock = ContinuousClock()
        var left = timeout
        while true {
            let start = clock.now
            guard await !condition() else { return }
            guard left > .zero else {
                XCTFail("Timed out waiting until \(description())", file: file, line: line)
                return
            }
            try? await Task.sleep(for: interval)
            left -= min(clock.now - start, .seconds(1))
        }
    }
}
