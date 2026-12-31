// swift-tools-version: 6.2
// The little that several modules share: logging, the identity of this build
// and of files. Nothing here knows about music or the App's interface.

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
    name: "MuciFoundation",
    platforms: [.macOS(.v26)],
    products: [.library(name: "MuciFoundation", targets: ["MuciFoundation"])],
    targets: [.target(name: "MuciFoundation", swiftSettings: settings)]
)
