// swift-tools-version: 6.2
// Keeps a library in step with other devices. `DeviceSyncRound` does the
// work against any `DeviceSyncService`; `MuciSyncService` is the first one.

import PackageDescription

let package = Package(
    name: "MuciSync",
    platforms: [.macOS(.v26)],
    products: [.library(name: "MuciSync", targets: ["MuciSync"])],
    dependencies: [.package(path: "../MuciLibraryStore"), .package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.12.1")],
    targets: [
        .target(name: "MuciSync", dependencies: ["MuciLibraryStore"], swiftSettings: [.swiftLanguageMode(.v6)]),
        .testTarget(name: "MuciSyncTests", dependencies: ["MuciSync", "MuciLibraryStore", .product(name: "GRDB", package: "GRDB.swift")], swiftSettings: [.swiftLanguageMode(.v6)]),
    ]
)
