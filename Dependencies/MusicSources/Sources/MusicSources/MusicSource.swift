import Foundation

/// What a source can do. A plugin has the capability when it exports the
/// function of the same name; the app offers nothing else for it.
public enum SourceCapability: String, Sendable, CaseIterable {
    case testConnection, library, search, stream, artwork, lyrics
    case playlists, playlist, liked, like, played
}

/// A place music comes from. IDs are the source's own and only mean something
/// together with the connection they came through.
public protocol MusicSource: Sendable {
    var capabilities: Set<SourceCapability> { get }

    /// A line about the server that answered.
    func testConnection() async throws -> String
    /// One page of everything the source holds.
    func library(_ kind: SourceItemKind, offset: Int) async throws -> SourcePage
    func search(_ query: String, kind: SourceItemKind, offset: Int) async throws -> SourcePage
    /// Where a song's audio is right now. Asked again whenever it is opened:
    /// addresses expire.
    func stream(_ trackID: String, quality: StreamQuality) async throws -> SourceStream
    func artwork(_ artworkID: String, size: Int) async throws -> SourceStream
    func lyrics(_ trackID: String) async throws -> SourceLyrics
    func playlists() async throws -> [SourcePlaylist]
    func playlist(_ id: String) async throws -> SourcePlaylist
    func liked(offset: Int) async throws -> SourcePage
    func like(_ trackID: String, _ on: Bool) async throws
    /// A song was heard, for the service's own history.
    func played(_ trackID: String, at date: Date) async throws
}

public enum SourceItemKind: String, Sendable, Codable {
    case tracks, albums, artists, playlists
}

public enum StreamQuality: String, Sendable, Codable {
    /// The file as the service holds it.
    case original
    case high, standard
}

public enum SourceError: Error, Equatable, Sendable {
    /// The service does not know this account, or no longer does.
    case signIn(String)
    /// Settings are missing or point at something else.
    case setup(String)
    /// This item cannot be had: removed, or not for this account.
    case unavailable(String)
    case unsupported(SourceCapability)
    /// The plugin reached for a host its manifest does not name.
    case hostNotAllowed(String)
    case timedOut
    /// Network trouble; worth another try.
    case unreachable(String)
    case failed(String)
}

// MARK: - What a source answers with

/// Plugins answer in JSON and may leave out anything but the ID and name.
/// Times are milliseconds.
public struct SourceArtist: Codable, Sendable, Equatable {
    public var id: String?
    public var name: String
    public var artwork: String?
}

public struct SourceAlbum: Codable, Sendable, Equatable {
    public var id: String?
    public var name: String
    public var artists: [SourceArtist]?
    public var artwork: String?
    public var year: Int?
    public var trackCount: Int?
}

public struct SourceTrack: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var artists: [SourceArtist]?
    public var album: SourceAlbum?
    public var duration: Int64?
    public var trackNumber: Int?
    public var discNumber: Int?
    public var year: Int?
    public var genre: String?
    /// The original file, as far as the service tells.
    public var type: String?
    public var size: Int64?
    public var bitRate: Int?
    public var sampleRate: Int?
    public var bitDepth: Int?
    public var channels: Int?
    public var artwork: String?
    public var liked: Bool?
    public var plays: Int?
    /// Evidence that two sources mean the same recording.
    public var isrc: [String]?
    public var musicBrainzID: String?
    public var unavailable: Bool?
}

public struct SourcePlaylist: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var description: String?
    public var artwork: String?
    public var trackCount: Int?
    /// The account may change it.
    public var editable: Bool?
    /// In order, repeats included.
    public var tracks: [SourceTrack]?
}

public struct SourcePage: Codable, Sendable, Equatable {
    public var tracks: [SourceTrack]?
    public var albums: [SourceAlbum]?
    public var artists: [SourceArtist]?
    public var playlists: [SourcePlaylist]?
    public var more: Bool?
}

public struct SourceStream: Codable, Sendable, Equatable {
    public var url: String
    /// File extension of what is served.
    public var type: String?
    public var headers: [String: String]?
}

public struct SourceLyrics: Codable, Sendable, Equatable {
    public struct Word: Codable, Sendable, Equatable {
        public var start: Int64
        public var end: Int64
        public var text: String
    }
    public struct Line: Codable, Sendable, Equatable {
        public var start: Int64
        public var end: Int64?
        public var text: String?
        public var words: [Word]?
    }
    public var lines: [Line]?
    /// False when the lines carry no times.
    public var synced: Bool?
}
