// swift-tools-version: 6.2
// Home, history and the pages of the library: lists, headers, menus, editors and
// dragging songs.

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
    name: "MuciLibraryPages",
    platforms: [.macOS(.v26)],
    products: [.library(name: "MuciLibraryPages", targets: ["MuciLibraryPages"])],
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
        .package(path: "../MuciMetadata"),
        .package(path: "../MuciModels"),
        .package(path: "../MuciPlayer"),
        .package(path: "../MuciSkins"),
        .package(path: "../MuciTheme"),
    ],
    targets: [
        .target(
            name: "MuciLibraryPages",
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
                "MuciPlayer",
                "MuciSkins",
                "MuciTheme",
                .product(name: "PopupKit", package: "PopupLab"),
            ],
            swiftSettings: settings
        ),
    ]
)
