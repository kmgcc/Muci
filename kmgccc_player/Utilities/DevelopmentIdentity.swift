import Foundation

/// The App built as "Muci Dev", with its own bundle identifier.
///
/// Preferences, Application Support, caches and permissions follow the bundle
/// identifier, so it starts as a separate installation next to the daily one.
/// The few locations that do not follow it consult this type.
nonisolated enum DevelopmentIdentity {
    static let bundleIdentifier = "kmgccc.player.dev"

    static let isActive = Bundle.main.bundleIdentifier == bundleIdentifier

    /// Application Support folder of data shared by every library.
    static var sharedSupportDirectoryName: String {
        isActive ? bundleIdentifier : "kmgccc_player"
    }

    /// Folder inside Music that holds the default library.
    static let musicDirectoryName = "Muci Dev"
}
