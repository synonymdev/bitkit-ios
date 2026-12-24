@testable import Bitkit
import XCTest

@MainActor
final class AppUpdateServiceTests: XCTestCase {
    private let service = AppUpdateService()

    private func manifest(minimum: Int = 200, latest: Int = 201, android: String = "null") -> Data {
        Data("""
        {"platforms":{
          "ios":{"version":"3.3.1","buildNumber":\(latest),"minimumSupportedBuild":\(minimum)},
          "android":\(android)
        }}
        """.utf8)
    }

    func testSharedManifestUsesOnlyIOSBuilds() async {
        let data = manifest(android: #"{"version":"3.3.0","buildNumber":300,"minimumSupportedBuild":300}"#)
        let cases: [(Int, AppUpdate?)] = [(199, .required), (200, .optional), (201, nil), (202, nil)]
        for (build, expected) in cases {
            await service.checkForAppUpdate(currentBuild: build) { data }
            XCTAssertEqual(service.availableUpdate, expected, "installed build \(build)")
        }
    }

    func testRequiredReleaseFollowedByOptionalPatch() async {
        await service.checkForAppUpdate(currentBuild: 199) { manifest(latest: 200) }
        XCTAssertEqual(service.availableUpdate, .required)
        await service.checkForAppUpdate(currentBuild: 199) { manifest() }
        XCTAssertEqual(service.availableUpdate, .required)
        await service.checkForAppUpdate(currentBuild: 200) { manifest() }
        XCTAssertEqual(service.availableUpdate, .optional)
    }

    func testFailedFetchAndInvalidPoliciesAllowStartupAndRetry() async {
        await service.checkForAppUpdate(currentBuild: 199) { throw URLError(.notConnectedToInternet) }
        XCTAssertNil(service.availableUpdate)
        let invalid = [
            manifest(minimum: 202), manifest(minimum: 0), manifest(minimum: -1), manifest(latest: Int(Int32.max) + 1),
            Data(#"{"platforms":{"ios":{"version":"  ","buildNumber":201,"minimumSupportedBuild":200}}}"#.utf8),
            Data(#"{"platforms":{"ios":{"version":"3.3.1","buildNumber":201,"minimumSupportedBuild":"200"}}}"#.utf8),
            Data(#"{"platforms":{"ios":{"version":"3.3.1","buildNumber":"201","minimumSupportedBuild":200}}}"#.utf8),
            Data("{}".utf8), Data("invalid".utf8),
            Data(#"{"platforms":{"ios":{"version":"3.3.1","buildNumber":201,"critical":true}}}"#.utf8),
        ]
        for data in invalid {
            await service.checkForAppUpdate(currentBuild: 199) { data }
            XCTAssertNil(service.availableUpdate)
        }
        await service.checkForAppUpdate(currentBuild: 199) { manifest() }
        XCTAssertEqual(service.availableUpdate, .required)
    }

    func testSupersededResponseCannotReplaceRequiredUpdate() async {
        await service.checkForAppUpdate(currentBuild: 199) {
            await service.checkForAppUpdate(currentBuild: 199) { manifest() }
            return manifest(minimum: 198)
        }
        XCTAssertEqual(service.availableUpdate, .required)
    }

    func testCancelledFetchCannotPublish() async {
        let check = Task {
            await service.checkForAppUpdate(currentBuild: 199) {
                withUnsafeCurrentTask { $0?.cancel() }
                return manifest()
            }
        }
        await check.value
        XCTAssertNil(service.availableUpdate)
    }
}
