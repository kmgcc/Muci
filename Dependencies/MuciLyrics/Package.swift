// swift-tools-version: 6.2
// Prepares lyrics and shows them on the surfaces of the window and the
// fullscreen player. The song and the time are handed in.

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
    name: "MuciLyrics",
    platforms: [.macOS(.v26)],
    products: [.library(name: "MuciLyrics", targets: ["MuciLyrics"])],
    dependencies: [
        .package(path: "../MuciColor"),
        .package(path: "../MuciFoundation"),
        .package(path: "../MuciMetadata"),
        .package(path: "../MuciModels"),
        .package(path: "../MuciTheme"),
        .package(url: "https://github.com/kmgcc/melismakit.git", revision: "90b32742826e50b6a91c9aaba1b12f39f84d3ef9"),
    ],
    targets: [
        .target(
            name: "MuciLyrics",
            dependencies: [
                "MuciColor",
                "MuciFoundation",
                "MuciMetadata",
                "MuciModels",
                "MuciTheme",
                .product(name: "MelismaFormats", package: "melismakit"),
                .product(name: "MelismaKit", package: "melismakit"),
                .product(name: "MelismaModel", package: "melismakit"),
                .product(name: "MelismaTTML", package: "melismakit"),
            ],
            swiftSettings: settings
        ),
    ]
)
