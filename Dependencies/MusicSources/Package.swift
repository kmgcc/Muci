// swift-tools-version: 6.2
// Where music that is not on this Mac comes from. A source is a plugin: a
// manifest and a script that says how to talk to one service. The package
// runs plugins and reads their audio; it knows nothing about the library, the
// player or any UI.

import PackageDescription

let package = Package(
    name: "MusicSources",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .library(name: "MusicSources", targets: ["MusicSources"]),
        // Development entry: try a plugin against a real server.
        .executable(name: "muci-source", targets: ["muci-source"]),
    ],
    targets: [
        .target(name: "MusicSources", resources: [.copy("Plugins")], swiftSettings: [.swiftLanguageMode(.v6)]),
        .executableTarget(name: "muci-source", dependencies: ["MusicSources"], swiftSettings: [.swiftLanguageMode(.v6)]),
        .testTarget(name: "MusicSourcesTests", dependencies: ["MusicSources"], swiftSettings: [.swiftLanguageMode(.v6)]),
    ]
)
