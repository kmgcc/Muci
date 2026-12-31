// swift-tools-version: 6.2
// Finds lyrics and song details at their providers, and compares titles and
// names. Which result a song keeps is decided by the App.

import PackageDescription

let settings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    // As the App's own target is compiled.
    .defaultIsolation(MainActor.self),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("MemberImportVisibility"),
]

let package = Package(
    name: "MuciMetadata",
    platforms: [.macOS(.v26)],
    products: [.library(name: "MuciMetadata", targets: ["MuciMetadata"])],
    dependencies: [.package(path: "../MuciBackgroundWork"), .package(path: "../MuciFoundation")],
    targets: [.target(name: "MuciMetadata", dependencies: ["MuciBackgroundWork", "MuciFoundation"], swiftSettings: settings)]
)
