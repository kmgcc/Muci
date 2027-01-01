import Foundation
import PluginKit

/// The JSON of the Subsonic API. Everything is optional: servers differ in
/// what they fill in.
enum Subsonic {
    /// `nil` when this is not a Subsonic answer at all.
    static func body(of data: Data) throws -> Body? {
        struct Envelope: Decodable {
            var body: Body
            enum CodingKeys: String, CodingKey { case body = "subsonic-response" }
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["subsonic-response"] is [String: Any] else { return nil }
        do { return try JSONDecoder().decode(Envelope.self, from: data).body }
        catch let error as DecodingError { throw SourceError.failed("unreadable answer at " + path(of: error)) }
    }

    /// With or without fractions of a second.
    static func date(_ text: String) -> Date? {
        (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text)) ?? (try? Date.ISO8601FormatStyle().parse(text))
    }

    private static func path(of error: DecodingError) -> String {
        let context: DecodingError.Context? = switch error {
        case .keyNotFound(_, let context), .typeMismatch(_, let context), .valueNotFound(_, let context),
             .dataCorrupted(let context): context
        @unknown default: nil
        }
        return context?.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: ".") ?? "?"
    }

    struct Body: Decodable {
        var status: String?
        var version: String?
        var type: String?
        var serverVersion: String?
        var openSubsonic: Bool?
        var error: Failure?
        var openSubsonicExtensions: Many<Extension>?
        var searchResult3: SearchResult?
        var starred2: SearchResult?
        var lyricsList: LyricsList?
        var playlists: Playlists?
        var playlist: Playlist?
        var song: Song?
    }

    struct Failure: Decodable { var code: Int?; var message: String? }
    struct Extension: Decodable { var name: String }
    struct SearchResult: Decodable { var song: Many<Song>?; var album: Many<Album>?; var artist: Many<Artist>? }
    struct Playlists: Decodable { var playlist: Many<Playlist>? }

    struct LyricsList: Decodable {
        struct Lyrics: Decodable {
            var kind: String?; var synced: Bool?; var offset: Double?; var line: Many<Line>?
            var agents: Many<Agent>?; var cueLine: Many<CueLine>?
        }
        struct Line: Decodable { var start: Double?; var value: String? }
        struct Agent: Decodable { var id: String; var role: String? }
        /// The words one singer has in the line at `index`.
        struct CueLine: Decodable {
            var index: Int; var start: Double?; var end: Double?; var value: String?; var agentId: String?; var cue: Many<Cue>?
        }
        /// `byteStart` counts in the UTF-8 of the line's `value`.
        struct Cue: Decodable { var start: Double; var end: Double?; var byteStart: Int?; var value: String? }
        var structuredLyrics: Many<Lyrics>?
    }

    /// Servers that convert from XML send a single item without its list.
    struct Many<Item: Decodable>: Decodable {
        var items: [Item]
        init(from decoder: any Decoder) throws {
            if var list = try? decoder.unkeyedContainer() {
                items = []
                while !list.isAtEnd { items.append(try list.decode(Item.self)) }
            } else {
                items = [try Item(from: decoder)]
            }
        }
    }

    /// Text in the specification, a number on some older servers.
    struct ID: Decodable {
        var text: String
        init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            text = try (try? value.decode(String.self)) ?? String(value.decode(Int64.self))
        }
        /// An empty ID means there is none.
        var known: String? { text.isEmpty ? nil : text }
    }

    struct Artist: Decodable {
        var id: ID?
        var name: String?
        var coverArt: String?
        var artist: SourceArtist { SourceArtist(id: id?.known, name: name ?? "", artworkID: coverArt.filled) }
    }

    struct Album: Decodable {
        var id: ID
        var name: String?
        var artist: String?
        var artistId: ID?
        var artists: Many<Artist>?
        var coverArt: String?
        var year: Int?
        var songCount: Int?

        var album: SourceAlbum {
            var album = SourceAlbum(id: id.known, title: name ?? "")
            album.artists = Subsonic.artists(artists, artist, artistId)
            album.artworkID = coverArt.filled
            album.year = year.filled
            album.trackCount = songCount
            return album
        }
    }

    struct Song: Decodable {
        var id: ID
        var title: String?
        var artist: String?
        var artistId: ID?
        var artists: Many<Artist>?
        var album: String?
        var albumId: ID?
        var albumArtists: Many<Artist>?
        var duration: Double?
        var track: Int?
        var discNumber: Int?
        var year: Int?
        var genre: String?
        var suffix: String?
        var size: Int64?
        var bitRate: Int?
        var samplingRate: Int?
        var bitDepth: Int?
        var channelCount: Int?
        var coverArt: String?
        var starred: String?
        var playCount: Int?
        var played: String?
        var isrc: Many<String>?
        var musicBrainzId: String?
    }

    struct Playlist: Decodable {
        var id: ID
        var name: String?
        var comment: String?
        var owner: String?
        var readonly: Bool?
        var songCount: Int?
        var coverArt: String?
        var changed: String?
        var entry: Many<Song>?

        func playlist(for account: String) -> SourcePlaylist {
            var list = SourcePlaylist(id: id.text, title: name ?? "")
            list.comment = comment.filled
            list.artworkID = coverArt.filled
            list.trackCount = songCount
            list.revision = changed.filled.map { "\($0) \(songCount ?? -1)" }
            // `readonly` is OpenSubsonic; otherwise only the owner may change a list.
            list.isEditable = readonly.map { !$0 } ?? owner.filled.map { $0 == account }
            return list
        }
    }

    fileprivate static func artists(_ many: Many<Artist>?, _ single: String?, _ singleID: ID?) -> [SourceArtist] {
        let named = (many?.items ?? []).map(\.artist).filter { Optional($0.name).named != nil }
        if !named.isEmpty { return named }
        return single.named.map { [SourceArtist(id: singleID?.known, name: $0)] } ?? []
    }
}

extension Subsonic.Song {
    /// `track` is the song's number on its album in the API.
    var asTrack: SourceTrack {
        var song = SourceTrack(id: id.text, title: title ?? "")
        song.artists = Subsonic.artists(artists, artist, artistId)
        if let name = album.named {
            var album = SourceAlbum(id: albumId?.known, title: name)
            album.artists = (albumArtists?.items ?? []).map(\.artist).filter { !$0.name.isEmpty }
            song.album = album
        }
        song.milliseconds = duration.map { Int64(($0 * 1000).rounded()) }
        song.trackNumber = track.filled
        song.discNumber = discNumber.filled
        song.year = year.filled
        song.genre = genre.filled
        song.file.type = suffix.filled
        song.file.bytes = size.filled
        song.file.kilobitsPerSecond = bitRate.filled
        song.file.sampleRate = samplingRate.filled
        song.file.bitDepth = bitDepth.filled
        song.file.channels = channelCount.filled
        song.artworkID = coverArt.filled
        song.isFavorite = starred.filled != nil
        song.favoriteSince = starred.filled.flatMap(Subsonic.date)
        song.playCount = playCount ?? 0
        song.isrc = isrc?.items ?? []
        song.musicBrainzID = musicBrainzId.filled
        return song
    }
}

/// Servers write "" and 0 for what they do not know.
private extension Optional where Wrapped == String {
    var filled: String? { self?.isEmpty == false ? self : nil }
    /// Navidrome names what has no name.
    var named: String? { filled.flatMap { ["[Unknown Album]", "[Unknown Artist]"].contains($0) ? nil : $0 } }
}
private extension Optional where Wrapped: BinaryInteger {
    var filled: Wrapped? { self == 0 ? nil : self }
}
