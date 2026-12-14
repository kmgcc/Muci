import Foundation
import GRDB

/// What the library knows about a file that is being imported.
public struct ImportMatch: Sendable, Equatable {
    public struct Segment: Sendable, Equatable {
        public var trackID: String
        public var segment: ImportedSegment
    }
    public enum Reason: Sendable, Equatable {
        /// Same source path, or the same file by volume and file ID.
        case location
        /// The original of a managed copy, or of a conversion.
        case origin
        /// Byte-identical content.
        case content
    }

    public var assetID: String
    public var isProgram: Bool
    public var trackIDs: [String]
    public var segments: [Segment]
    public var removedSegments: Set<Int>
    public var reason: Reason
    /// SACD area and CUE sheet chosen before.
    public var preferredArea: Int?
    public var preferredCue: String?

    public init(assetID: String, isProgram: Bool = false, trackIDs: [String], segments: [Segment] = [], removedSegments: Set<Int> = [],
                reason: Reason = .location, preferredArea: Int? = nil, preferredCue: String? = nil) {
        self.assetID = assetID
        self.isProgram = isProgram
        self.trackIDs = trackIDs
        self.segments = segments
        self.removedSegments = removedSegments
        self.reason = reason
        self.preferredArea = preferredArea
        self.preferredCue = preferredCue
    }
}

public struct ImportLookup: Sendable {
    /// By the file's place in the request.
    public var matches: [Int: ImportMatch] = [:]
    /// Files the user removed: an automatic scan passes them by.
    public var ignored: Set<Int> = []
}

/// Identities of originals the library no longer points at: files copied
/// into a managed library, NCM files, movies. Read once per import.
struct ImportOrigins: Sendable {
    var byFile: [String: String] = [:]
    var byPath: [String: String] = [:]

    static func key(_ volume: String?, _ fileID: Int64?) -> String? {
        guard let volume, !volume.isEmpty, let fileID else { return nil }
        return "\(volume):\(fileID)"
    }

    /// This version's shape, or v1's fingerprint (`identity` inside, or the
    /// identity itself).
    static func identity(_ json: LJ) -> (volume: String?, fileID: Int64?) {
        let legacy = LegacyFileIdentity(json["identity"].exists ? json["identity"] : json)
        return (json["volumeUUID"].string ?? legacy.volumeUUID, (json["fileID"].value as? NSNumber)?.int64Value ?? legacy.fileID)
    }

    mutating func add(_ asset: String, json: LJ, path: String? = nil) {
        let identity = Self.identity(json)
        if let key = Self.key(identity.volume, identity.fileID) { byFile[key] = asset }
        if let path = path ?? json["path"].string { byPath[path] = asset }
    }
}

extension LibraryStore {
    /// The JSON an import keeps of the original file.
    static func originJSON(path: String, stat: ImportFileStat) -> String {
        let object: [String: Any] = ["path": path, "volumeUUID": stat.volumeUUID ?? "", "fileID": stat.fileID,
                                     "size": stat.size, "mtimeNs": stat.mtimeNs]
        return String(decoding: (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8), as: UTF8.self)
    }

    func importOrigins() throws -> ImportOrigins {
        try pool.read { db in
            var origins = ImportOrigins()
            func json(_ text: String) -> LJ { LJ(try? JSONSerialization.jsonObject(with: Data(text.utf8))) }
            let copies = try Row.fetchCursor(db, sql: "SELECT media_asset_id, import_fingerprint FROM track WHERE import_fingerprint IS NOT NULL")
            while let row = try copies.next() { origins.add(row["media_asset_id"], json: json(row["import_fingerprint"])) }
            let conversions = try Row.fetchCursor(db, sql: """
                SELECT output_media_asset_id, source_path, source_identity FROM conversion_record WHERE output_media_asset_id IS NOT NULL
                """)
            while let row = try conversions.next() {
                origins.add(row["output_media_asset_id"], json: json(row["source_identity"] ?? "{}"), path: row["source_path"])
            }
            let movies = try Row.fetchCursor(db, sql: "SELECT media_asset_id, video_source FROM media_location WHERE video_source IS NOT NULL")
            while let row = try movies.next() {
                let source = json(row["video_source"])
                origins.add(row["media_asset_id"], json: source["fingerprint"], path: source["path"].string)
            }
            return origins
        }
    }

    /// Index lookups for one batch: source path, then volume and file ID,
    /// then the originals of copies and conversions.
    func importLookup(_ files: [ScannedFile], origins: ImportOrigins) throws -> ImportLookup {
        guard !files.isEmpty else { return ImportLookup() }
        return try pool.read { db in
            var assets: [Int: (String, ImportMatch.Reason)] = [:]
            var result = ImportLookup()
            let byPath = try db.cachedStatement(sql: "SELECT media_asset_id FROM media_location WHERE source_id = ? AND relative_path = ?")
            let byFile = try db.cachedStatement(sql: "SELECT media_asset_id FROM media_location WHERE volume_uuid = ? AND file_id = ? LIMIT 1")
            let rules = try Row.fetchAll(db, sql: "SELECT volume_uuid, file_id, last_known_path FROM ignore_rule")
            let ignoredFiles = Set(rules.compactMap { ImportOrigins.key($0["volume_uuid"], $0["file_id"]) })
            // A rule with a file identity follows the file, not the path: a
            // different file put there later is new.
            let ignoredPaths = Set(rules.compactMap { ($0["file_id"] as Int64?) == nil ? $0["last_known_path"] as String? : nil })
            for (index, file) in files.enumerated() {
                let fileID = file.fileID.map { Int64(bitPattern: $0) }
                let key = ImportOrigins.key(file.volumeUUID, fileID)
                if let source = file.sourceID, let asset = try String.fetchOne(byPath, arguments: [source, file.relativePath]) {
                    assets[index] = (asset, .location)
                } else if let volume = file.volumeUUID, let fileID, let asset = try String.fetchOne(byFile, arguments: [volume, fileID]) {
                    assets[index] = (asset, .location)
                } else if let asset = key.flatMap({ origins.byFile[$0] }) ?? origins.byPath[file.url.path] {
                    assets[index] = (asset, .origin)
                }
                if key.map(ignoredFiles.contains) == true || ignoredPaths.contains(file.url.path) { result.ignored.insert(index) }
            }
            let known = try Self.importMatches(db, assets: Set(assets.values.map(\.0)))
            for (index, (asset, reason)) in assets {
                guard var match = known[asset] else { continue }
                match.reason = reason
                result.matches[index] = match
            }
            return result
        }
    }

    private static func importMatches(_ db: Database, assets: Set<String>) throws -> [String: ImportMatch] {
        guard !assets.isEmpty else { return [:] }
        let json = EffectiveMetadata.jsonArray(Array(assets))
        var result: [String: ImportMatch] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT id, kind, segment_preferences FROM media_asset WHERE id IN (SELECT value FROM json_each(?))", arguments: [json]) {
            let preferences = LJ((row["segment_preferences"] as String?).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) })
            result[row["id"]] = ImportMatch(assetID: row["id"], isProgram: (row["kind"] as String) == "program", trackIDs: [], segments: [],
                                            removedSegments: [], reason: .location,
                                            preferredArea: preferences["area"].int, preferredCue: preferences["cue"].string)
        }
        for row in try Row.fetchAll(db, sql: """
            SELECT id, media_asset_id, segment_index, segment_start, segment_length, segment_timescale, segment_area FROM track
            WHERE media_asset_id IN (SELECT value FROM json_each(?)) ORDER BY segment_index, added_at, id
            """, arguments: [json]) {
            let asset: String = row["media_asset_id"]
            result[asset]?.trackIDs.append(row["id"])
            if let index: Int = row["segment_index"] {
                result[asset]?.segments.append(.init(trackID: row["id"], segment: ImportedSegment(
                    index: index, start: row["segment_start"] ?? 0, length: row["segment_length"] ?? 0, timescale: row["segment_timescale"] ?? 1,
                    area: (row["segment_area"] as String?).flatMap(Int.init))))
            }
        }
        for row in try Row.fetchAll(db, sql: "SELECT media_asset_id, segment_index FROM track_segment_state WHERE media_asset_id IN (SELECT value FROM json_each(?))",
                                    arguments: [json]) {
            result[row["media_asset_id"]]?.removedSegments.insert(row["segment_index"])
        }
        // An asset without tracks has nothing to reuse.
        return result.filter { !$0.value.trackIDs.isEmpty }
    }

    /// The one track whose file has the same bytes, among those in the
    /// library before `time`. Only files of the same size are hashed; two or
    /// more equal ones are no answer (v1: import as new).
    public func importContentMatch(_ file: URL, size: Int64, before time: Int64) throws -> ImportMatch? {
        let rows = try pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT ml.id, ml.media_asset_id, ml.kind, ml.managed_path, ml.relative_path, ml.last_known_path, ml.content_digest, ml.mtime_ns,
                       ml.video_source, s.last_known_path AS root, s.kind AS source_kind
                FROM media_asset a JOIN media_location ml ON ml.media_asset_id = a.id LEFT JOIN source s ON s.id = ml.source_id
                WHERE a.kind = 'file' AND a.byte_size = ?
                  AND EXISTS (SELECT 1 FROM track t WHERE t.media_asset_id = a.id AND t.added_at < ?)
                """, arguments: [size, time])
        }
        guard !rows.isEmpty, let digest = HashFileArea.hashFile(file) else { return nil }
        var matched: Set<String> = []
        var computed: [(String, String)] = []
        for row in rows {
            let asset: String = row["media_asset_id"]
            if matched.contains(asset) { continue }
            var known: String? = row["content_digest"]
            if known == nil {
                let url: URL? = if let managed: String = row["managed_path"] { media.url(managed) }
                    else { (row["last_known_path"] as String?).map { URL(fileURLWithPath: $0) } }
                if let url, ImportFileStat.of(url)?.size == size, let hash = HashFileArea.hashFile(url) {
                    known = hash
                    computed.append((row["id"], hash))
                }
            }
            if known == digest { matched.insert(asset) }
        }
        if !computed.isEmpty {
            // A cache of what was just read, not library data: no change batch.
            let digests = computed
            try pool.write { db in
                for (id, hash) in digests {
                    try db.execute(sql: "UPDATE media_location SET content_digest = ? WHERE id = ? AND content_digest IS NULL", arguments: [hash, id])
                }
            }
        }
        guard matched.count == 1, let asset = matched.first else { return nil }
        var match = try pool.read { db in try Self.importMatches(db, assets: [asset])[asset] }
        match?.reason = .content
        return match
    }

    /// Tracks that look like the same recording: same title and artist, and
    /// a length within `toleranceMs` (v1 `classifyMetadataSimilarity`).
    public func similarTracks(title: String, artist: String, durationMs: Int64, toleranceMs: Int64, before time: Int64) throws -> [(trackID: String, assetID: String)] {
        guard durationMs > 0 else { return [] }
        let titleKey = LibraryText.normalize(title, fallback: ""), artistKey = LibraryText.normalizeArtist(artist)
        return try pool.read { db in
            var result: [(String, String)] = []
            let rows = try Row.fetchCursor(db, sql: """
                SELECT id, media_asset_id, title, artist_display FROM track
                WHERE segment_index IS NULL AND duration_ms BETWEEN ? AND ? AND added_at < ? ORDER BY added_at, id
                """, arguments: [durationMs - toleranceMs, durationMs + toleranceMs, time])
            while let row = try rows.next() {
                guard LibraryText.normalize(row["title"], fallback: "") == titleKey,
                      LibraryText.normalizeArtist(row["artist_display"]) == artistKey else { continue }
                result.append((row["id"], row["media_asset_id"]))
            }
            return result
        }
    }
}
