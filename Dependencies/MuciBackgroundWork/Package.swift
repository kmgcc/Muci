// swift-tools-version: 6.2
// Decides when work that nobody waits for may run, one unit at a time, so it
// never competes with playback or the screen. What the work is belongs to the
// caller.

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
    name: "MuciBackgroundWork",
    platforms: [.macOS(.v26)],
    products: [.library(name: "MuciBackgroundWork", targets: ["MuciBackgroundWork"])],
    dependencies: [.package(path: "../MuciFoundation")],
    targets: [.target(name: "MuciBackgroundWork", dependencies: ["MuciFoundation"], swiftSettings: settings)]
)
