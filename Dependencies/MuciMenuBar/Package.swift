// swift-tools-version: 6.2
// Draws the menu bar item: the logo, the transport buttons and the scrolling
// lyrics. What to show is handed in by the App.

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
    name: "MuciMenuBar",
    platforms: [.macOS(.v26)],
    products: [.library(name: "MuciMenuBar", targets: ["MuciMenuBar"])],
    dependencies: [
        .package(path: "../MotionKit"),
        .package(path: "../MuciAudio"),
        .package(path: "../MuciColor"),
        .package(path: "../MuciInterface"),
        .package(path: "../MuciModels"),
        .package(path: "../MuciSkins"),
        .package(url: "https://github.com/kmgcc/melismakit.git", revision: "90b32742826e50b6a91c9aaba1b12f39f84d3ef9"),
    ],
    targets: [
        .target(
            name: "MuciMenuBar",
            dependencies: [
                "MotionKit",
                "MuciAudio",
                "MuciColor",
                "MuciInterface",
                "MuciModels",
                "MuciSkins",
                .product(name: "MelismaKit", package: "melismakit"),
                .product(name: "MelismaModel", package: "melismakit"),
            ],
            swiftSettings: settings
        ),
    ]
)
