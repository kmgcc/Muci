import AVFoundation
import Foundation

/// What the import needs from one audio file. Artwork bytes live only inside
/// the per-file task: the pipeline writes them to `Artwork/` and keeps the
/// hash (design §9.5 「资源不在内存里攒」).
public struct ExtractedMetadata: Sendable {
    public var title: String?
    public var artist: String?
    public var album: String?
    public var trackNumber: Int?
    public var year: Int?
    public var genre: String?
    public var durationMs: Int64
    public var artwork: Data?
    public var artworkExt: String
    public var lyrics: String?

    public init(title: String? = nil, artist: String? = nil, album: String? = nil, trackNumber: Int? = nil,
                year: Int? = nil, genre: String? = nil, durationMs: Int64, artwork: Data? = nil,
                artworkExt: String = "jpg", lyrics: String? = nil) {
        self.title = title
        self.artist = artist
        self.album = album
        self.trackNumber = trackNumber
        self.year = year
        self.genre = genre
        self.durationMs = durationMs
        self.artwork = artwork
        self.artworkExt = artworkExt
        self.lyrics = lyrics
    }
}

public protocol MetadataReader: Sendable {
    func read(_ file: ScannedFile) async throws -> ExtractedMetadata
}

/// AVFoundation reader, close to v1 `ImportMetadataExtractor`.
public struct AVFoundationMetadataReader: MetadataReader {
    public init() {}

    public func read(_ file: ScannedFile) async throws -> ExtractedMetadata {
        let asset = AVURLAsset(url: file.url)
        let (duration, items) = try await asset.load(.duration, .metadata)
        var result = ExtractedMetadata(durationMs: Int64((duration.seconds.isFinite ? duration.seconds : 0) * 1000))
        for item in items {
            switch item.commonKey {
            case .commonKeyTitle?: result.title = try? await item.load(.stringValue)
            case .commonKeyArtist?: result.artist = try? await item.load(.stringValue)
            case .commonKeyAlbumName?: result.album = try? await item.load(.stringValue)
            case .commonKeyType?: result.genre = try? await item.load(.stringValue)
            case .commonKeyArtwork?:
                if result.artwork == nil, let data = try? await item.load(.dataValue) {
                    result.artwork = data
                    result.artworkExt = data.starts(with: [0x89, 0x50, 0x4E, 0x47]) ? "png" : "jpg"
                }
            default:
                switch item.identifier?.rawValue {
                case "id3/USLT": result.lyrics = try? await item.load(.stringValue)
                case "id3/TRCK":
                    let text = try? await item.load(.stringValue)
                    result.trackNumber = text.flatMap { Int($0.split(separator: "/").first ?? "") }
                case "id3/TYER", "id3/TDRC":
                    let text = try? await item.load(.stringValue)
                    result.year = text.flatMap { Int($0.prefix(4)) }
                case "id3/TCON": result.genre = try? await item.load(.stringValue)
                default: break
                }
            }
        }
        return result
    }
}

/// Deterministic reader for virtual files (tests): every 10 tracks share an
/// album and its artwork, so dedupe and the byte budget are exercised
/// without touching audio files.
public struct SyntheticMetadataReader: MetadataReader {
    public var artworkBytes: Int
    public var lyricsBytes: Int

    public init(artworkBytes: Int = 64 * 1024, lyricsBytes: Int = 2 * 1024) {
        self.artworkBytes = artworkBytes
        self.lyricsBytes = lyricsBytes
    }

    public func read(_ file: ScannedFile) async throws -> ExtractedMetadata {
        let index = Int(file.fileID ?? 0)
        let album = index / 10
        var artwork = Data(count: artworkBytes)
        artwork.withUnsafeMutableBytes { raw in
            var seed = UInt64(album &+ 1) &* 0x9E37_79B9_7F4A_7C15
            for offset in stride(from: 0, to: raw.count - 7, by: 8) {
                seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
                raw.storeBytes(of: seed, toByteOffset: offset, as: UInt64.self)
            }
        }
        return ExtractedMetadata(
            title: "Track \(index)",
            artist: "Artist \(album % 97)",
            album: "Album \(album)",
            trackNumber: index % 10 + 1,
            year: 1990 + album % 30,
            genre: "Genre \(album % 12)",
            durationMs: 180_000 + Int64(index % 120) * 1000,
            artwork: artwork,
            lyrics: String(repeating: "歌", count: lyricsBytes / 3)
        )
    }
}

/// Virtual file source for tests: yields `count` files in batches without
/// any directory on disk.
public struct VirtualBatchSequence: AsyncSequence, Sendable {
    public typealias Element = [ScannedFile]
    let count: Int
    let batchSize: Int

    public init(count: Int, batchSize: Int) {
        self.count = count
        self.batchSize = batchSize
    }

    public func makeAsyncIterator() -> Iterator { Iterator(count: count, batchSize: batchSize) }

    public struct Iterator: AsyncIteratorProtocol {
        let count: Int
        let batchSize: Int
        var next = 0

        public mutating func next() async throws -> [ScannedFile]? {
            guard next < count else { return nil }
            let end = Swift.min(count, next + batchSize)
            defer { next = end }
            return (next..<end).map { index in
                ScannedFile(
                    url: URL(fileURLWithPath: "/virtual/\(index / 10)/\(index).mp3"),
                    relativePath: "\(index / 10)/\(index).mp3",
                    volumeUUID: "VIRTUAL",
                    fileID: UInt64(index),
                    size: 4_000_000,
                    mtimeNs: 0
                )
            }
        }
    }
}
