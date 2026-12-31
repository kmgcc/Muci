// swift-tools-version: 6.2
// Holds the current theme and the colours taken from each artwork. What is
// playing and what the listener chose are handed in by the App.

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
    name: "MuciTheme",
    platforms: [.macOS(.v26)],
    products: [.library(name: "MuciTheme", targets: ["MuciTheme"])],
    dependencies: [.package(path: "../MuciColor"), .package(path: "../MuciFoundation")],
    targets: [.target(name: "MuciTheme", dependencies: ["MuciColor", "MuciFoundation"], swiftSettings: settings)]
)
