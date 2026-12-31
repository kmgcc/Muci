// swift-tools-version: 6.2
// Draws and simulates the Christmas scene. When it appears and where its
// window sits are decided by the App.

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
    name: "MuciChristmas",
    platforms: [.macOS(.v26)],
    products: [.library(name: "MuciChristmas", targets: ["MuciChristmas"])],
    targets: [.target(name: "MuciChristmas", swiftSettings: settings)]
)
