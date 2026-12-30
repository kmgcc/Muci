import Foundation

public protocol ServerProbing: Sendable {
    /// Checks address and account, and says what the server can do.
    func probe() async throws -> ServerReport
}

public struct ServerReport: Sendable, Equatable {
    public var name: String
    public var version: String
    /// Only what is known for certain; everything else stays unconfirmed.
    public var supports: [PluginOperation: Bool]
    /// How songs can be streamed, best first.
    public var qualities: [StreamQuality]
    public init(name: String, version: String, supports: [PluginOperation: Bool] = [:], qualities: [StreamQuality] = StreamQuality.standard) {
        self.name = name
        self.version = version
        self.supports = supports
        self.qualities = qualities
    }
}

/// A `nil` query lists everything.
public protocol CatalogProviding: Sendable {
    func tracks(matching query: String?, from offset: Int) async throws -> SourcePage<SourceTrack>
    func albums(matching query: String?, from offset: Int) async throws -> SourcePage<SourceAlbum>
    func artists(matching query: String?, from offset: Int) async throws -> SourcePage<SourceArtist>
}

public protocol StreamProviding: Sendable {
    /// Asked again whenever the song is opened: addresses expire.
    /// `quality` is one the plugin named or a standard one, `second` more than
    /// 0 only where that quality `startsLater`.
    func stream(of trackID: String, quality: StreamQuality, from second: Int) async throws -> SourceStream
}

public extension StreamProviding {
    func stream(of trackID: String, quality: StreamQuality) async throws -> SourceStream {
        try await stream(of: trackID, quality: quality, from: 0)
    }
}

public protocol ArtworkProviding: Sendable {
    func artwork(_ artworkID: String, size: Int) async throws -> PluginRequest
}

public protocol LyricsProviding: Sendable {
    /// `nil` when there are none for this song.
    func lyrics(for song: LyricsQuery) async throws -> SourceLyrics?
}

public protocol PlaylistReading: Sendable {
    func playlists() async throws -> [SourcePlaylist]
    /// Its songs in order, repeats included.
    func tracks(inPlaylist id: String) async throws -> [SourceTrack]
}

public protocol PlaylistEditing: Sendable {
    func createPlaylist(_ title: String, tracks: [String]) async throws -> SourcePlaylist
    /// The playlist holds exactly these songs afterwards, or is as it was.
    func replaceTracks(_ tracks: [String], inPlaylist id: String) async throws
    /// At the end.
    func addTracks(_ tracks: [String], toPlaylist id: String) async throws
    func describePlaylist(_ id: String, title: String, comment: String) async throws
    func deletePlaylist(_ id: String) async throws
}

public protocol FavoriteHandling: Sendable {
    func favorites(from offset: Int) async throws -> SourcePage<SourceTrack>
    func setFavorite(_ trackID: String, _ on: Bool) async throws
}

public protocol PlayReporting: Sendable {
    /// A song was heard, for the service's own history.
    func reportPlay(of trackID: String, at date: Date) async throws
    /// Whether the service has a play of this song from then or later; `nil`
    /// when it does not say. Asked when the answer to a report got lost.
    func hasPlay(of trackID: String, at date: Date) async throws -> Bool?
}

public enum SourceError: Error, Equatable, Sendable {
    /// The address is missing or belongs to something else.
    case setup(String)
    /// Plain http to an address where the system asks for https.
    case needsSecureAddress
    /// The service does not accept this account, or no longer does.
    case signIn(String)
    /// The account may not do this to this item.
    case notPermitted(String)
    /// The item is not there.
    case notFound(String)
    /// The server answered that it cannot do this at all.
    case notSupported(String)
    case notOffered(PluginOperation)
    /// The plugin is switched off.
    case stopped
    case hostNotAllowed(String)
    case timedOut
    /// Network trouble; worth another try.
    case unreachable(String)
    case failed(String)
}
