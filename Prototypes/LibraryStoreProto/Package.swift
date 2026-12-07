// swift-tools-version: 6.2
// Library V2 phase 2 prototype. Not part of the shipped App; see
// docs-private/workstreams/library-v2/implementation-plan.md (阶段 2).

import PackageDescription

let package = Package(
    name: "LibraryStoreProto",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "LibraryStoreProto", targets: ["LibraryStoreProto"]),
        .executable(name: "proto-import", targets: ["proto-import"]),
        .executable(name: "proto-migrate", targets: ["proto-migrate"]),
        .executable(name: "proto-query", targets: ["proto-query"]),
    ],
    dependencies: [
        // GRDB 7.12.1 tag tarball, vendored locally because GitHub fetches were failing.
        .package(path: ".vendor/GRDB.swift"),
    ],
    targets: [
        .target(
            name: "LibraryStoreProto",
            dependencies: [.product(name: "GRDB", package: "GRDB.swift")],
            linkerSettings: [.linkedLibrary("icucore")]
        ),
        .executableTarget(
            name: "proto-import",
            dependencies: ["LibraryStoreProto"]
        ),
        .executableTarget(
            name: "proto-migrate",
            dependencies: ["LibraryStoreProto"]
        ),
        .executableTarget(
            name: "proto-query",
            dependencies: ["LibraryStoreProto", .product(name: "GRDB", package: "GRDB.swift")]
        ),
        .testTarget(
            name: "LibraryStoreProtoTests",
            dependencies: ["LibraryStoreProto"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
