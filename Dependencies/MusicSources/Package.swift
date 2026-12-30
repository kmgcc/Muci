// swift-tools-version: 6.2
// Where music and lyrics that are not on this Mac come from.
//
// PluginKit is the contract: what a plugin is, what it can offer and whether
// that is available right now. It has no network, library or UI.
// MusicSources is Muci's side of a connection (routes, sign-in, downloads) and
// the plugins that come with the app.

import PackageDescription

let package = Package(
    name: "MusicSources",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .library(name: "MusicSources", targets: ["PluginKit", "MusicSources"]),
        // Development entry: try a plugin against a real server.
        .executable(name: "muci-source", targets: ["muci-source"]),
    ],
    targets: [
        .target(name: "PluginKit", swiftSettings: [.swiftLanguageMode(.v6)]),
        .target(name: "MusicSources", dependencies: ["PluginKit"], swiftSettings: [.swiftLanguageMode(.v6)]),
        .executableTarget(name: "muci-source", dependencies: ["MusicSources"], swiftSettings: [.swiftLanguageMode(.v6)]),
        .testTarget(name: "MusicSourcesTests", dependencies: ["PluginKit", "MusicSources"], swiftSettings: [.swiftLanguageMode(.v6)]),
    ]
)
