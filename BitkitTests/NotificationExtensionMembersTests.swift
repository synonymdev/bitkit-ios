import XCTest

/// The notification extension runs beside the app and must never open the on-chain store, which one process may use at a
/// time. So no file it compiles names a type of the on-chain wallet.
final class NotificationExtensionMembersTests: XCTestCase {
    func testNoFileOfTheNotificationExtensionNamesTheOnchainWallet() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let project = root.appendingPathComponent("Bitkit.xcodeproj/project.pbxproj")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: project.path), "The sources are not on this machine")
        let members = try members(of: "BitkitNotification", project: String(contentsOf: project, encoding: .utf8))
        XCTAssertTrue(members.contains("Services/CoreService.swift"), "\(members)")

        var files = members.filter { $0.hasSuffix(".swift") }.map { root.appendingPathComponent("Bitkit/\($0)") }
        let own = root.appendingPathComponent("BitkitNotification")
        files += try FileManager.default.contentsOfDirectory(at: own, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        let forbidden = [
            "OnchainWallets", "OnchainWalletService", "OnchainWalletStarter", "OnchainWalletWiring", "OnchainReadiness", "OnchainWalletStorage",
            "OnchainBackend", "OnchainReader", "CoreOnchainReader", "LdkOnchainReader", "openOnchainWallet",
        ]
        for file in files {
            for line in try String(contentsOf: file, encoding: .utf8).components(separatedBy: .newlines) {
                let code = line.components(separatedBy: "//")[0]
                for name in forbidden {
                    XCTAssertNil(code.range(of: "\\b\(name)", options: .regularExpression), "\(file.lastPathComponent) names \(name): \(line)")
                }
            }
        }
    }

    /// The files of the app's folder that the target compiles too.
    private func members(of target: String, project: String) throws -> [String] {
        var members: [String] = []
        for block in project.components(separatedBy: "membershipExceptions = (").dropFirst() {
            let parts = block.components(separatedBy: ");")
            guard parts.count > 1, parts[1].components(separatedBy: ";")[0].contains("/* \(target) */") else { continue }
            members += parts[0].components(separatedBy: ",").map {
                $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"").union(.whitespacesAndNewlines))
            }
        }
        return members.filter { $0.contains("/") }
    }
}
