// swift-tools-version: 6.2
// The skin engine, the skins that come with the App and their backgrounds.
// Components that need windows and menus are registered by the App.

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
    name: "MuciSkins",
    platforms: [.macOS(.v26)],
    products: [.library(name: "MuciSkins", targets: ["MuciSkins"])],
    dependencies: [
        .package(path: "../../Tools/PopupLab"),
        .package(path: "../MotionKit"),
        .package(path: "../MuciAudio"),
        .package(path: "../MuciBackgroundWork"),
        .package(path: "../MuciColor"),
        .package(path: "../MuciFoundation"),
        .package(path: "../MuciInterface"),
        .package(path: "../MuciLibraryStore"),
        .package(path: "../MuciLyrics"),
        .package(path: "../MuciModels"),
        .package(path: "../MuciPlayer"),
        .package(path: "../MuciTheme"),
        .package(path: "../PlayerAutomation"),
        .package(url: "https://github.com/kmgcc/melismakit.git", revision: "90b32742826e50b6a91c9aaba1b12f39f84d3ef9"),
    ],
    targets: [
        .target(
            name: "MuciSkins",
            dependencies: [
                "MotionKit",
                "MuciAudio",
                "MuciBackgroundWork",
                "MuciColor",
                "MuciFoundation",
                "MuciInterface",
                "MuciLibraryStore",
                "MuciLyrics",
                "MuciModels",
                "MuciPlayer",
                "MuciTheme",
                .product(name: "MelismaBackground", package: "melismakit"),
                .product(name: "MelismaControls", package: "melismakit"),
                .product(name: "MelismaKit", package: "melismakit"),
                .product(name: "MelismaModel", package: "melismakit"),
                .product(name: "PlayerAutomationProtocol", package: "PlayerAutomation"),
                .product(name: "PopupKit", package: "PopupLab"),
            ],
            swiftSettings: settings
        ),
    ]
)
