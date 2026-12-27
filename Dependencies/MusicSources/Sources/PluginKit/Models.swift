import Foundation

/// One logical source and account, made by Muci when it is added. Every
/// address of the same server belongs to the same instance.
public struct SourceInstanceID: Hashable, Codable, Sendable {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public static func new() -> Self { .init(UUID().uuidString) }
}

/// A song somewhere else. The item ID only means something with its instance.
public struct RemoteTrackID: Hashable, Codable, Sendable {
    public let source: SourceInstanceID
    public let item: String
    public init(source: SourceInstanceID, item: String) {
        self.source = source
        self.item = item
    }
}

public struct SourcePage<Item: Sendable>: Sendable {
    public var items: [Item]
    /// Where to go on; `nil` at the end.
    public var next: Int?
    public init(_ items: [Item], next: Int? = nil) {
        self.items = items
        self.next = next
    }
}

public struct SourceArtist: Sendable, Equatable {
    public var id: String?
    public var name: String
    public var artworkID: String?
    public init(id: String? = nil, name: String, artworkID: String? = nil) {
        self.id = id
        self.name = name
        self.artworkID = artworkID
    }
}

public struct SourceAlbum: Sendable, Equatable {
    public var id: String?
    public var title: String
    public var artists: [SourceArtist] = []
    public var artworkID: String?
    public var year: Int?
    public var trackCount: Int?
    public init(id: String? = nil, title: String) {
        self.id = id
        self.title = title
    }
}

public struct SourceTrack: Sendable, Equatable {
    /// The original file, as far as the service tells.
    public struct File: Sendable, Equatable {
        public var type: String?
        public var bytes: Int64?
        public var kilobitsPerSecond: Int?
        public var sampleRate: Int?
        public var bitDepth: Int?
        public var channels: Int?
        public init() {}
    }

    public var id: String
    public var title: String
    public var artists: [SourceArtist] = []
    public var album: SourceAlbum?
    public var milliseconds: Int64?
    public var trackNumber: Int?
    public var discNumber: Int?
    public var year: Int?
    public var genre: String?
    public var file = File()
    public var artworkID: String?
    public var isFavorite = false
    public var playCount = 0
    /// Evidence that two sources mean the same recording.
    public var isrc: [String] = []
    public var musicBrainzID: String?
    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }
}

public struct SourcePlaylist: Sendable, Equatable {
    public var id: String
    public var title: String
    public var comment: String?
    public var artworkID: String?
    public var trackCount: Int?
    /// Whether this account may change it; `nil` when the server does not say.
    public var isEditable: Bool?
    /// Differs once anything about it has changed; `nil` when the server does not say.
    public var revision: String?
    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }
}

public enum StreamQuality: String, Sendable, Codable {
    /// The file as the service holds it.
    case original
    case high, standard
}

/// How to ask for a song's audio. Muci adds route and sign-in when it opens it.
public struct SourceStream: Sendable, Equatable {
    public var request: PluginRequest
    /// File extension, where the service converts the song.
    public var fileType: String?
    public init(_ request: PluginRequest, fileType: String? = nil) {
        self.request = request
        self.fileType = fileType
    }
}

public struct LyricsQuery: Sendable, Equatable {
    /// The song's own ID, when it comes from the same connection.
    public var trackID: String?
    public var title: String
    public var artist: String
    public var album: String?
    public var milliseconds: Int64?
    public init(trackID: String? = nil, title: String, artist: String, album: String? = nil, milliseconds: Int64? = nil) {
        self.trackID = trackID
        self.title = title
        self.artist = artist
        self.album = album
        self.milliseconds = milliseconds
    }
}

/// Times are milliseconds.
public struct SourceLyrics: Sendable, Equatable {
    public struct Word: Sendable, Equatable {
        public var start: Int64
        public var end: Int64
        public var text: String
        public init(start: Int64, end: Int64, text: String) {
            self.start = start
            self.end = end
            self.text = text
        }
    }
    public struct Line: Sendable, Equatable {
        /// `nil` in lyrics without times.
        public var start: Int64?
        public var end: Int64?
        public var text: String
        public var words: [Word] = []
        public init(start: Int64?, text: String) {
            self.start = start
            self.text = text
        }
    }
    public var lines: [Line]
    public var isSynced: Bool { lines.contains { $0.start != nil } }
    public init(lines: [Line]) { self.lines = lines }
}
