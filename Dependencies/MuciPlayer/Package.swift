// swift-tools-version: 6.2
// The library, imports, covers, the queue, playback and what is playing. Crash
// notes, caches and the chosen skin are handed in by the App.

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
    name: "MuciPlayer",
    platforms: [.macOS(.v26)],
    products: [.library(name: "MuciPlayer", targets: ["MuciPlayer"])],
    dependencies: [
        .package(path: "../MotionKit"),
        .package(path: "../MuciAudio"),
        .package(path: "../MuciBackgroundWork"),
        .package(path: "../MuciColor"),
        .package(path: "../MuciFoundation"),
        .package(path: "../MuciInterface"),
        .package(path: "../MuciLibraryStore"),
        .package(path: "../MuciLyrics"),
        .package(path: "../MuciMetadata"),
        .package(path: "../MuciModels"),
        .package(path: "../MuciTheme"),
        .package(path: "../MusicSources"),
        .package(path: "../PlayerAutomation"),
        .package(url: "https://github.com/kmgcc/melismakit.git", revision: "90b32742826e50b6a91c9aaba1b12f39f84d3ef9"),
    ],
    targets: [
        .target(
            name: "MuciPlayer",
            dependencies: [
                "MotionKit",
                "MuciAudio",
                "MuciBackgroundWork",
                "MuciColor",
                "MuciFoundation",
                "MuciInterface",
                "MuciLibraryStore",
                "MuciLyrics",
                "MuciMetadata",
                "MuciModels",
                "MuciTheme",
                .product(name: "MelismaKit", package: "melismakit"),
                .product(name: "MelismaModel", package: "melismakit"),
                .product(name: "MelismaTTML", package: "melismakit"),
                .product(name: "MusicSources", package: "MusicSources"),
                .product(name: "PlayerAutomationProtocol", package: "PlayerAutomation"),
            ],
            swiftSettings: settings
        ),
    ]
)
