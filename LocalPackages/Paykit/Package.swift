// swift-tools-version: 5.9
import PackageDescription

// Paykit v0.2 from a local paykit-rs build, until a v0.2 release is published.
// scripts/fetch-paykit.sh copies PaykitFFI.xcframework and Sources/Paykit here (both gitignored).
let package = Package(
    name: "Paykit",
    platforms: [.iOS(.v15)],
    products: [.library(name: "Paykit", targets: ["Paykit"])],
    targets: [
        .binaryTarget(name: "PaykitFFI", path: "PaykitFFI.xcframework"),
        .target(name: "Paykit", dependencies: ["PaykitFFI"]),
    ],
    swiftLanguageVersions: [.v5]
)
