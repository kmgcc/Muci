// swift-tools-version: 6.2
// Decoding, rendering, effects, loudness, spectrum and the capture of other
// Apps' sound. What to play, the queue, the library and every window belong to
// the App, which hands in what is needed here.

import PackageDescription

let settings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    // As the App's own target is compiled.
    .defaultIsolation(MainActor.self),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("MemberImportVisibility"),
    // The per-sample kernels cannot keep up with real time at -Onone.
    .unsafeFlags(["-O"], .when(configuration: .debug)),
]

let package = Package(
    name: "MuciAudio",
    platforms: [.macOS(.v26)],
    products: [.library(name: "MuciAudio", targets: ["MuciAudio"])],
    dependencies: [.package(path: "../MuciFoundation")],
    targets: [
        .target(name: "MuciAudio", dependencies: ["MuciFoundation"], swiftSettings: settings),
    ]
)
