// swift-tools-version: 6.2
// What the App knows of a song, its lyrics and sound, and the listener's
// settings. No services, nothing on screen.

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
    name: "MuciModels",
    platforms: [.macOS(.v26)],
    products: [.library(name: "MuciModels", targets: ["MuciModels"])],
    dependencies: [
        .package(path: "../MuciAudio"),
        .package(path: "../MuciBackgroundWork"),
        .package(path: "../MuciColor"),
        .package(path: "../MuciFoundation"),
        .package(path: "../MuciMetadata"),
        .package(path: "../MuciTheme"),
        .package(path: "../MusicSources"),
    ],
    targets: [
        .target(
            name: "MuciModels",
            dependencies: [
                "MuciAudio",
                "MuciBackgroundWork",
                "MuciColor",
                "MuciFoundation",
                "MuciMetadata",
                "MuciTheme",
                .product(name: "MusicSources", package: "MusicSources"),
            ],
            swiftSettings: settings
        ),
    ]
)
