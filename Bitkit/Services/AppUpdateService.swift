import Combine
import Foundation

enum AppUpdate: Equatable {
    case required
    case optional
}

private struct AppUpdateRelease: Decodable {
    struct Platforms: Decodable {
        let ios: Policy
    }

    struct Policy: Decodable {
        let version: String
        let buildNumber: Int
        let minimumSupportedBuild: Int

        func update(for currentBuild: Int) -> AppUpdate? {
            guard currentBuild > 0, !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  buildNumber <= Int32.max,
                  minimumSupportedBuild > 0, minimumSupportedBuild <= buildNumber,
                  currentBuild < buildNumber
            else { return nil }

            return currentBuild < minimumSupportedBuild ? .required : .optional
        }
    }

    let platforms: Platforms
}

@MainActor
final class AppUpdateService: ObservableObject {
    static let shared = AppUpdateService()

    @Published private(set) var availableUpdate: AppUpdate?
    private var latestCheck: UUID?

    func checkForAppUpdate() async {
        guard let buildString = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              let currentBuild = Int(buildString),
              let url = URL(string: Env.updaterUrl)
        else { return }

        await checkForAppUpdate(currentBuild: currentBuild) {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
                throw URLError(.badServerResponse)
            }
            return data
        }
    }

    func checkForAppUpdate(currentBuild: Int, fetch: () async throws -> Data) async {
        let check = UUID()
        latestCheck = check
        do {
            let data = try await fetch()
            guard latestCheck == check, !Task.isCancelled else { return }
            let release = try JSONDecoder().decode(AppUpdateRelease.self, from: data)
            availableUpdate = release.platforms.ios.update(for: currentBuild)
        } catch {
            Logger.error("Failed to check for app update: \(error)", context: "AppUpdateService")
        }
    }
}
