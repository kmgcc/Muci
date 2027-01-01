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
    /// When it became one, if the service tells.
    public var favoriteSince: Date?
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

/// One way a service can send its songs. The plugin says which there are, from
/// what the service offers or of its own; the listener picks one.
public struct StreamQuality: Hashable, Sendable, Identifiable {
    /// Says something to its plugin alone.
    public var id: String
    /// Shown instead of the bit rate.
    public var name: String?
    /// At most; `nil` for the original.
    public var kilobitsPerSecond: Int?
    /// The format the service converts to, such as "Opus".
    public var format: String?
    /// The service can begin a conversion at a later second of the song.
    public var startsLater: Bool

    public init(id: String, name: String? = nil, kilobitsPerSecond: Int?, format: String? = nil, startsLater: Bool = false) {
        self.id = id
        self.name = name
        self.kilobitsPerSecond = kilobitsPerSecond
        self.format = format
        self.startsLater = startsLater
    }

    /// The file as the service holds it.
    public static let original = Self(id: "original", kilobitsPerSecond: nil)
    /// Where a plugin names no others.
    public static let standard: [Self] = [.original, .init(id: "320", kilobitsPerSecond: 320), .init(id: "128", kilobitsPerSecond: 128)]

    public var isOriginal: Bool { kilobitsPerSecond == nil }

    /// This one among what a service offers, or what comes closest to it
    /// without using more.
    public func closest(in offered: [Self]) -> Self {
        if let same = offered.first(where: { $0.id == id }) { return same }
        guard let limit = kilobitsPerSecond else { return .original }
        let converted = offered.filter { !$0.isOriginal }.sorted { $0.kilobitsPerSecond ?? 0 < $1.kilobitsPerSecond ?? 0 }
        return converted.last { $0.kilobitsPerSecond ?? 0 <= limit } ?? converted.first ?? .original
    }
}

/// How to ask for a song's audio. Muci adds route and sign-in when it opens it.
public struct SourceStream: Sendable, Equatable {
    public var request: PluginRequest
    public init(_ request: PluginRequest) { self.request = request }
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
        /// `nil`: until the next word.
        public var end: Int64?
        /// With the space that follows it.
        public var text: String
        public init(start: Int64, end: Int64?, text: String) {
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
        /// Empty when only the line has a time.
        public var words: [Word] = []
        /// Sung behind the line, as in brackets.
        public var background: [Word] = []
        /// Sung by someone other than the main singer.
        public var isOtherSinger = false
        public init(start: Int64?, text: String) {
            self.start = start
            self.text = text
        }
    }
    public var lines: [Line]
    public var isSynced: Bool { lines.contains { $0.start != nil } }
    public init(lines: [Line]) { self.lines = lines }
}
