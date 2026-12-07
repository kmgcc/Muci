// swift-tools-version: 6.2
// Library V2 store (design.md §1): one SQLite database per library through
// GRDB. Nothing here runs on the main actor or imports UI frameworks; the
// App reaches it only through `LibraryStore`'s async API and value types.

import PackageDescription

let package = Package(
    name: "MuciLibraryStore",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "MuciLibraryStore", targets: ["MuciLibraryStore"]),
        // Development entry: migrate, import, query and bench real library copies.
        .executable(name: "muci-library", targets: ["muci-library"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.12.1"),
    ],
    targets: [
        .target(
            name: "MuciLibraryStore",
            dependencies: [.product(name: "GRDB", package: "GRDB.swift")],
            swiftSettings: [.swiftLanguageMode(.v6)],
            // ICU collation keys (design §8.4).
            linkerSettings: [.linkedLibrary("icucore")]
        ),
        .executableTarget(
            name: "muci-library",
            dependencies: ["MuciLibraryStore", .product(name: "GRDB", package: "GRDB.swift")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "MuciLibraryStoreTests",
            dependencies: ["MuciLibraryStore", .product(name: "GRDB", package: "GRDB.swift")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
