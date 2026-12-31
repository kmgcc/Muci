import Foundation

/// The App built as "Muci Dev", with its own bundle identifier.
///
/// Preferences, Application Support, caches and permissions follow the bundle
/// identifier, so it starts as a separate installation next to the daily one.
/// The few locations that do not follow it consult this type.
///
/// `kmgccc.player.dev.<name>` is a further separate installation, so a branch
/// can be tried while another development build keeps running.
public nonisolated enum DevelopmentIdentity {
    private static let baseIdentifier = "kmgccc.player.dev"

    private static let bundleIdentifier = Bundle.main.bundleIdentifier ?? ""

    public static let isActive = bundleIdentifier == baseIdentifier
        || bundleIdentifier.hasPrefix(baseIdentifier + ".")

    /// Application Support folder of data shared by every library.
    public static var sharedSupportDirectoryName: String {
        isActive ? bundleIdentifier : "kmgccc_player"
    }

    /// Folder inside Music that holds the default library.
    public static let musicDirectoryName = bundleIdentifier.hasPrefix(baseIdentifier + ".")
        ? "Muci Dev " + bundleIdentifier.dropFirst(baseIdentifier.count + 1)
        : "Muci Dev"
}
