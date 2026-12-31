import Foundation

/// What the open library does with music files. Screens ask for the ability
/// they need, not for the kind of library: songs from a server fit into both
/// kinds and bring neither ability.
public nonisolated struct LibraryCapabilities: Equatable, Sendable {
    /// Songs come from folders the listener chose: those can be browsed,
    /// scanned and followed by playlists, and songs can be filed into them.
    public let followsFolders: Bool
    /// Added audio is copied into the library, which then owns the file.
    public let storesAudio: Bool

    public init(_ mode: MusicLibraryMode) {
        followsFolders = mode == .referenced
        storesAudio = mode == .managed
    }
}
