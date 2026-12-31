import Foundation

/// JSON-compatible catalog values preserve new provider fields without a
/// database migration every time a service adds a credit or an artwork trait.
public nonisolated indirect enum MusicMetadataValue: Codable, Equatable, Sendable {
    case string(String), number(Double), bool(Bool), object([String: Self]), array([Self]), null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([String: Self].self) { self = .object(value) }
        else { self = .array(try container.decode([Self].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    public var text: String? {
        switch self {
        case .string(let value): value.isEmpty ? nil : value
        case .number(let value): value == value.rounded() ? String(Int(value)) : String(value)
        case .bool(let value): value ? "true" : "false"
        default: nil
        }
    }

    public var strings: [String] {
        if case .array(let values) = self { return values.compactMap(\.text) }
        return text.map { [$0] } ?? []
    }

    public var dictionary: [String: Self]? {
        if case .object(let values) = self { return values }
        return nil
    }
}

public nonisolated struct MusicEnrichmentQuery: Codable, Equatable, Sendable {
    public var key: String
    public var title: String
    public var artist: String
    public var album: String
    public var duration: Double
    public var appleSongID: String? = nil
    public var appleAlbumID: String? = nil
    public var storefront: String? = nil
    public var isrc: String? = nil
    public var seedAttributes: [String: MusicMetadataValue]? = nil
    public var storedMotionArtwork: TrackMotionArtwork? = nil
    public var albumArtist: String? = nil
    public var sourceAlbumIdentity: String? = nil

    public init(
        key: String,
        title: String,
        artist: String,
        album: String,
        duration: Double,
        appleSongID: String? = nil,
        appleAlbumID: String? = nil,
        storefront: String? = nil,
        isrc: String? = nil,
        seedAttributes: [String: MusicMetadataValue]? = nil,
        storedMotionArtwork: TrackMotionArtwork? = nil,
        albumArtist: String? = nil,
        sourceAlbumIdentity: String? = nil
    ) {
        self.key = key
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration
        self.appleSongID = appleSongID
        self.appleAlbumID = appleAlbumID
        self.storefront = storefront
        self.isrc = isrc
        self.seedAttributes = seedAttributes
        self.storedMotionArtwork = storedMotionArtwork
        self.albumArtist = albumArtist
        self.sourceAlbumIdentity = sourceAlbumIdentity
    }
}

public nonisolated struct MotionArtworkDescriptor: Codable, Equatable, Sendable {
    public var kind: String
    public var url: String
    public var width: Int? = nil
    public var height: Int? = nil

    public init(kind: String, url: String, width: Int? = nil, height: Int? = nil) {
        self.kind = kind
        self.url = url
        self.width = width
        self.height = height
    }
}

public nonisolated struct MusicEnrichmentResult: Codable, Equatable, Sendable {
    public var source: String
    public var songID: String? = nil
    public var albumID: String? = nil
    var storefront: String? = nil
    public var confidence: Double? = nil
    public var attributes: [String: MusicMetadataValue]? = nil
    public var resources: [String: MusicMetadataValue]? = nil
    public var lyricsTTML: String? = nil
    public var motion: [MotionArtworkDescriptor]? = nil
    public var matchKind: String? = nil
    var cacheTimestamp: MusicMetadataValue? = nil
    public var lyricsLocalizations: [String: String]? = nil

    public init(
        source: String,
        songID: String? = nil,
        albumID: String? = nil,
        storefront: String? = nil,
        confidence: Double? = nil,
        attributes: [String: MusicMetadataValue]? = nil,
        resources: [String: MusicMetadataValue]? = nil,
        lyricsTTML: String? = nil,
        motion: [MotionArtworkDescriptor]? = nil,
        matchKind: String? = nil,
        cacheTimestamp: MusicMetadataValue? = nil,
        lyricsLocalizations: [String: String]? = nil
    ) {
        self.source = source
        self.songID = songID
        self.albumID = albumID
        self.storefront = storefront
        self.confidence = confidence
        self.attributes = attributes
        self.resources = resources
        self.lyricsTTML = lyricsTTML
        self.motion = motion
        self.matchKind = matchKind
        self.cacheTimestamp = cacheTimestamp
        self.lyricsLocalizations = lyricsLocalizations
    }
}

/// Where an explicit motion artwork choice applies.
public nonisolated enum MotionArtworkScope: String, Sendable, CaseIterable, Identifiable {
    /// Every song of the album that has no choice of its own.
    case album
    /// This song only; the album's artwork stays as it is.
    case track

    public var id: String { rawValue }
}

public nonisolated struct StoredMotionArtwork: Codable, Equatable, Sendable {
    public var kind: String
    public var relativePath: String
    public var sourceURL: String
    public var startTime: Double
    public var duration: Double
    public var width: Int?
    public var height: Int?

    public init(
        kind: String,
        relativePath: String,
        sourceURL: String,
        startTime: Double,
        duration: Double,
        width: Int? = nil,
        height: Int? = nil
    ) {
        self.kind = kind
        self.relativePath = relativePath
        self.sourceURL = sourceURL
        self.startTime = startTime
        self.duration = duration
        self.width = width
        self.height = height
    }
}

public nonisolated struct MotionArtworkResource: Hashable, Sendable {
    public var url: URL
    public var startTime: Double
    public var duration: Double

    public init(url: URL, startTime: Double, duration: Double) {
        self.url = url
        self.startTime = startTime
        self.duration = duration
    }
}

public nonisolated struct MusicEnrichmentRecord: Codable, Equatable, Sendable {
    public var version = 2
    public var query: MusicEnrichmentQuery
    public var results: [MusicEnrichmentResult] = []
    public var assets: [StoredMotionArtwork] = []
    public var manualMotionSelection: MusicEnrichmentResult? = nil
    public var manualAttributes: [String: MusicMetadataValue]? = nil
    public var albumMotionIdentity: String? = nil
    public var updatedAt = Date()

    public init(
        version: Int = 2,
        query: MusicEnrichmentQuery,
        results: [MusicEnrichmentResult] = [],
        assets: [StoredMotionArtwork] = [],
        manualMotionSelection: MusicEnrichmentResult? = nil,
        manualAttributes: [String: MusicMetadataValue]? = nil,
        albumMotionIdentity: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.version = version
        self.query = query
        self.results = results
        self.assets = assets
        self.manualMotionSelection = manualMotionSelection
        self.manualAttributes = manualAttributes
        self.albumMotionIdentity = albumMotionIdentity
        self.updatedAt = updatedAt
    }

    public mutating func merge(_ result: MusicEnrichmentResult) {
        // Keep arrival order: a late provider fills gaps instead of replacing
        // already visible information. Retain every provider's full snapshot.
        if let index = results.firstIndex(where: { $0.source == result.source }) {
            results[index] = result
        } else {
            results.append(result)
        }
        updatedAt = Date()
    }

    public var attributes: [String: MusicMetadataValue] {
        var values = manualAttributes ?? [:]
        for (key, value) in query.seedAttributes ?? [:] where values[key] == nil { values[key] = value }
        for result in results {
            for (key, value) in result.attributes ?? [:] where values[key] == nil || (values[key] == .null && manualAttributes?[key] == nil) {
                values[key] = value
            }
        }
        return values
    }

    public var resolvedAppleSongID: String? {
        query.appleSongID ?? results.first(where: { $0.source == "appleWeb" || $0.source == "appleCache" })?.songID
    }

    public var attributeSources: [String: String] {
        var sources = (manualAttributes ?? [:]).mapValues { _ in "userMetadata" }
        var values = manualAttributes ?? [:]
        for (key, value) in query.seedAttributes ?? [:] where values[key] == nil {
            values[key] = value
            sources[key] = "originalMetadata"
        }
        for result in results {
            for (key, value) in result.attributes ?? [:] where values[key] == nil || (values[key] == .null && manualAttributes?[key] == nil) {
                values[key] = value
                sources[key] = result.source
            }
        }
        return sources
    }

    public var lyricsSource: String? {
        guard let text = lyricsTTML else { return nil }
        return results.first(where: { $0.lyricsTTML == text })?.source
    }

    public var lyricsTTML: String? {
        results.compactMap(\.lyricsTTML).filter { !$0.isEmpty }.max {
            $0.components(separatedBy: "<span").count < $1.components(separatedBy: "<span").count
        }
    }

    public var motionDescriptors: [MotionArtworkDescriptor] {
        var seen = Set<String>()
        let albumResults = results.filter { result in
            guard query.sourceAlbumIdentity != nil else { return true }
            if let albumName = result.attributes?["albumName"]?.text {
                return MusicAlbumMotionIdentity.normalized(albumName) == MusicAlbumMotionIdentity.normalized(query.album)
            }
            return query.appleAlbumID != nil && result.albumID == query.appleAlbumID
        }
        let descriptors = manualMotionSelection?.motion ?? albumResults.flatMap { $0.motion ?? [] }
        return descriptors.filter { seen.insert($0.url).inserted }
    }
}

/// Catalog identities remain distinct even when display names happen to match.
public nonisolated struct MusicAlbumMotionIdentity: Sendable, Equatable {
    public var key: String
    public var catalogAlbumID: String?
    public var fallbackKey: String?

    public init(key: String, catalogAlbumID: String? = nil, fallbackKey: String? = nil) {
        self.key = key
        self.catalogAlbumID = catalogAlbumID
        self.fallbackKey = fallbackKey
    }

    static func normalized(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The first credited artist: "A, B", "A & B" and "A feat. B" all name A.
    static func primaryArtist(_ value: String) -> String {
        let pattern = #"[,，、;；/&＆（(]|\s+(?:feat\.?|ft\.?|featuring|with|x|×|vs\.?)\s+"#
        let first = value.range(of: pattern, options: [.regularExpression, .caseInsensitive])
            .map { String(value[..<$0.lowerBound]) } ?? value
        let trimmed = first.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? value.trimmingCharacters(in: .whitespacesAndNewlines) : trimmed
    }
}

extension MusicEnrichmentRecord {
    public nonisolated var motionAlbumIdentity: MusicAlbumMotionIdentity? {
        let album = MusicAlbumMotionIdentity.normalized(query.album)
        // Without an album artist, a song credited "A, B" belongs with A's album.
        let artist = [query.albumArtist, query.seedAttributes?["albumArtistName"]?.text,
                      MusicAlbumMotionIdentity.primaryArtist(query.artist)]
            .compactMap { $0 }.map(MusicAlbumMotionIdentity.normalized).first(where: { !$0.isEmpty }) ?? ""
        let fallback = album.isEmpty || artist.isEmpty ? nil : "named:\(album)\u{0}\(artist)"
        let inheritedCatalog = albumMotionIdentity.flatMap { $0.hasPrefix("apple:") ? String($0.dropFirst(6)) : nil }
        // A song's own choice may come from another release; it says nothing about the local album.
        let storedCatalog = query.storedMotionArtwork.flatMap { $0.isUserSelected ? nil : $0.catalogAlbumID }
        if let source = query.sourceAlbumIdentity {
            let matching = results.first { result in
                guard result.source == "appleWeb" || result.source == "appleCache",
                      let name = result.attributes?["albumName"]?.text else { return false }
                return MusicAlbumMotionIdentity.normalized(name) == album
            }
            let key = "source:\(source)"
            let inherited = query.storedMotionArtwork?.albumIdentity == key ? storedCatalog : nil
            return MusicAlbumMotionIdentity(key: key, catalogAlbumID: query.appleAlbumID ?? matching?.albumID ?? inherited,
                fallbackKey: key)
        }
        let catalog = query.appleAlbumID ?? results.first(where: { $0.source == "appleWeb" || $0.source == "appleCache" })?.albumID ?? storedCatalog ?? inheritedCatalog
        if let catalog, !catalog.isEmpty {
            return MusicAlbumMotionIdentity(key: "apple:\(catalog)", catalogAlbumID: catalog, fallbackKey: fallback)
        }
        guard let fallback else { return nil }
        return MusicAlbumMotionIdentity(key: fallback, catalogAlbumID: nil, fallbackKey: fallback)
    }
}

/// The motion artwork a song shows. Full provider responses stay in the
/// library's enrichment records.
public nonisolated struct TrackMotionArtwork: Codable, Equatable, Sendable {
    public var assets: [StoredMotionArtwork]
    public var isUserSelected: Bool
    public var catalogAlbumID: String?
    var albumIdentity: String? = nil

    init(importedAssets: [StoredMotionArtwork]) {
        assets = importedAssets
        isUserSelected = true
        catalogAlbumID = nil
    }

    init(snapshot: MusicEnrichmentSnapshot) {
        assets = snapshot.record.assets
        isUserSelected = snapshot.record.manualMotionSelection != nil
        catalogAlbumID = snapshot.record.manualMotionSelection?.albumID ?? snapshot.record.motionAlbumIdentity?.catalogAlbumID
        albumIdentity = isUserSelected ? nil : snapshot.record.albumMotionIdentity
    }

    /// The album's artwork as shown by a song without its own choice.
    public init(albumAssets: [StoredMotionArtwork], catalogAlbumID: String?, albumIdentity: String) {
        assets = albumAssets
        isUserSelected = false
        self.catalogAlbumID = catalogAlbumID
        self.albumIdentity = albumIdentity
    }

    func resource(kind: String, libraryRootURL: URL) -> MotionArtworkResource? {
        guard let asset = assets.first(where: { $0.kind == kind }),
              !asset.relativePath.hasPrefix("/"),
              !asset.relativePath.split(separator: "/").contains("..") else { return nil }
        let libraryRelative = asset.relativePath.hasPrefix("Tracks/") || asset.relativePath.hasPrefix("Enrichment/")
        let base = libraryRelative ? libraryRootURL : libraryRootURL.appendingPathComponent("Enrichment")
        let url = base.appendingPathComponent(asset.relativePath)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return MotionArtworkResource(url: url, startTime: asset.startTime, duration: asset.duration)
    }
}

public nonisolated struct MusicEnrichmentSnapshot: Equatable, Sendable {
    public var record: MusicEnrichmentRecord
    public var squareArtwork: MotionArtworkResource?
    public var tallArtwork: MotionArtworkResource?
    public var artworkData: Data? = nil
    public var lyricsTTML: String? = nil
    public var lyricsIdentity: String? = nil

    public init(
        record: MusicEnrichmentRecord,
        squareArtwork: MotionArtworkResource? = nil,
        tallArtwork: MotionArtworkResource? = nil,
        artworkData: Data? = nil,
        lyricsTTML: String? = nil,
        lyricsIdentity: String? = nil
    ) {
        self.record = record
        self.squareArtwork = squareArtwork
        self.tallArtwork = tallArtwork
        self.artworkData = artworkData
        self.lyricsTTML = lyricsTTML
        self.lyricsIdentity = lyricsIdentity
    }

    public var attributes: [String: MusicMetadataValue] { record.attributes }
}
