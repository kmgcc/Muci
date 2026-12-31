// swift-tools-version: 6.2
// Turns the colours of an artwork into the colours of the interface. The
// current theme and its changes belong to `ThemeStore` in the App.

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
    name: "MuciColor",
    platforms: [.macOS(.v26)],
    products: [.library(name: "MuciColor", targets: ["MuciColor"])],
    dependencies: [.package(path: "../MuciFoundation")],
    targets: [.target(name: "MuciColor", dependencies: ["MuciFoundation"], swiftSettings: settings)]
)
