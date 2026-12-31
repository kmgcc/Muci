// swift-tools-version: 6.2
// Controls, dialogs, glass and motion that every page shares. They know nothing
// of the library or of what is playing.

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
    name: "MuciInterface",
    platforms: [.macOS(.v26)],
    products: [.library(name: "MuciInterface", targets: ["MuciInterface"])],
    dependencies: [
        .package(path: "../../Tools/PopupLab"),
        .package(path: "../MotionKit"),
        .package(path: "../MuciAudio"),
        .package(path: "../MuciColor"),
        .package(path: "../MuciFoundation"),
        .package(path: "../MuciMetadata"),
        .package(path: "../MuciModels"),
        .package(path: "../MuciTheme"),
        .package(url: "https://github.com/kmgcc/melismakit.git", revision: "90b32742826e50b6a91c9aaba1b12f39f84d3ef9"),
    ],
    targets: [
        .target(
            name: "MuciInterface",
            dependencies: [
                "MotionKit",
                "MuciAudio",
                "MuciColor",
                "MuciFoundation",
                "MuciMetadata",
                "MuciModels",
                "MuciTheme",
                .product(name: "MelismaControls", package: "melismakit"),
                .product(name: "PopupKit", package: "PopupLab"),
            ],
            swiftSettings: settings
        ),
    ]
)
