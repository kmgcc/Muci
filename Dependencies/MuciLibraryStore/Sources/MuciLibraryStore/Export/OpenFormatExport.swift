import Foundation
import GRDB

/// What an open-format export wrote.
public struct OpenFormatExportResult: Sendable, Equatable {
    public var tracks = 0
    public var playlists = 0
    public var files = 0
    public var bytes: Int64 = 0
    /// Files that could not be read, by name.
    public var failures: [String] = []
}

/// The whole library as plain files (design §19.1): `library.json`,
/// `tracks.jsonl`, `albums.jsonl`, `artists.jsonl`, `playlists.json`,
/// `history.jsonl`, `resources/<hash>.<ext>` for covers and lyrics,
/// `motion/<hash>.<ext>`, and the audio when asked for.
extension LibraryStore {
    public typealias ExportProgress = @Sendable (_ done: Int, _ total: Int, _ phase: String) async -> Void

    /// What the export's files take, from what the database knows of them.
    public func openFormatSize(includesAudio: Bool) throws -> Int64 {
        try pool.read { db in
            try Int64.fetchOne(db, sql: """
                SELECT (SELECT coalesce(sum(byte_size), 0) FROM resource WHERE hash IN (SELECT resource_hash FROM resource_link))
                     + (SELECT coalesce(sum(byte_size), 0) FROM motion_artwork WHERE hash IN (SELECT motion_hash FROM motion_link))
                     + (SELECT CASE WHEN ? THEN coalesce(sum(byte_size), 0) ELSE 0 END FROM media_asset WHERE id IN (SELECT media_asset_id FROM track)
                        AND id NOT IN (SELECT media_asset_id FROM media_location WHERE kind = 'remote'))
                """, arguments: [includesAudio]) ?? 0
        }
    }

    /// Writes into `directory`, which must not exist yet: the export is made
    /// beside it and takes its name when complete. `sources`: where each
    /// source's files are now.
    @concurrent
    public func exportOpenFormat(to directory: URL, includesAudio: Bool, sources: [String: URL],
                                 progress: ExportProgress = { _, _, _ in }) async throws -> OpenFormatExportResult {
        let staging = directory.deletingLastPathComponent().appendingPathComponent(".\(directory.lastPathComponent).\(UUID().uuidString).partial", isDirectory: true)
        let files = FileManager.default
        try files.createDirectory(at: staging, withIntermediateDirectories: false)
        do {
            let result = try await writeOpenFormat(to: staging, includesAudio: includesAudio, sources: sources, progress: progress)
            try Task.checkCancellation()
            try files.moveItem(at: staging, to: directory)
            return result
        } catch {
            try? files.removeItem(at: staging)
            throw error
        }
    }

    private func writeOpenFormat(to root: URL, includesAudio: Bool, sources: [String: URL], progress: ExportProgress) async throws -> OpenFormatExportResult {
        let files = FileManager.default
        var result = OpenFormatExportResult()
        result.bytes += try exportInfo(includesAudio: includesAudio, to: root)
        let copies = try exportFiles(includesAudio: includesAudio, sources: sources)
        let audio = Dictionary(copies.compactMap { copy -> (String, String)? in
            guard let id = copy.assetID, let source = copy.source, files.isReadableFile(atPath: source.path) else { return nil }
            return (id, copy.path)
        }, uniquingKeysWith: { first, _ in first })
        let ids = try trackIDs(matching: .all([]), orderedBy: [TrackOrdering(.addedAt)]).value
        let total = ids.count + copies.count
        var done = 0

        let tracks = try OpenFormat.Lines(root.appendingPathComponent("tracks.jsonl"))
        for start in stride(from: 0, to: ids.count, by: 200) {
            try Task.checkCancellation()
            let page = Array(ids[start..<min(start + 200, ids.count)])
            result.tracks += try exportTracks(page, audio: audio, to: tracks)
            done += page.count
            await progress(done, total, "tracks")
        }
        result.bytes += try tracks.finish()
        result.bytes += try exportEntities(to: root)
        let playlists = try playlistRecords().value.map { try OpenFormat.Playlist($0, trackIDs: self.playlistTrackIDs($0.id)) }
        result.playlists = playlists.count
        result.bytes += try OpenFormat.write(playlists, to: root.appendingPathComponent("playlists.json"))
        result.bytes += try exportHistory(to: root)
        result.files = 6

        for directory in Set(copies.map { ($0.path as NSString).deletingLastPathComponent }).union(["resources"]) {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(directory, isDirectory: true), withIntermediateDirectories: true)
        }
        let lyrics = try exportLyrics(to: root.appendingPathComponent("resources", isDirectory: true))
        result.files += lyrics.count
        result.bytes += lyrics.bytes
        for copy in copies {
            try Task.checkCancellation()
            if let source = copy.source, let size = try? OpenFormat.copy(source, to: root.appendingPathComponent(copy.path)) {
                result.files += 1
                result.bytes += size
            } else {
                result.failures.append(copy.name)
            }
            done += 1
            await progress(done, total, "files")
        }
        return result
    }

    private func exportInfo(includesAudio: Bool, to root: URL) throws -> Int64 {
        let info = try pool.read { db in
            OpenFormat.Library(try Row.fetchOne(db, sql: "SELECT * FROM library")!,
                               sources: try Row.fetchAll(db, sql: "SELECT id, display_name, kind FROM source ORDER BY display_name, id"), includesAudio: includesAudio)
        }
        return try OpenFormat.write(info, to: root.appendingPathComponent("library.json"))
    }

    private func exportTracks(_ ids: [String], audio: [String: String], to lines: OpenFormat.Lines) throws -> Int {
        let records = try trackRecords(ids).value
        let extras = try pool.read { db in try OpenFormat.TrackExtras(db, ids) }
        for record in records { try lines.append(OpenFormat.Track(record, extras, audioFile: audio[record.assetID])) }
        return records.count
    }

    private func exportEntities(to root: URL) throws -> Int64 {
        func pages(_ name: String, _ write: (OpenFormat.Lines, Int) throws -> Int) throws -> Int64 {
            let lines = try OpenFormat.Lines(root.appendingPathComponent(name))
            var offset = 0
            while true {
                try Task.checkCancellation()
                let count = try write(lines, offset)
                guard count > 0 else { return try lines.finish() }
                offset += count
            }
        }
        return try pages("artists.jsonl") { lines, offset in
            let page = try self.artistRecords(offset: offset, limit: 500).value.records
            for artist in page { try lines.append(OpenFormat.Artist(artist)) }
            return page.count
        } + pages("albums.jsonl") { lines, offset in
            let page = try self.albumRecords(offset: offset, limit: 500).value.records
            for album in page { try lines.append(OpenFormat.Album(album)) }
            return page.count
        }
    }

    private func exportHistory(to root: URL) throws -> Int64 {
        let lines = try OpenFormat.Lines(root.appendingPathComponent("history.jsonl"))
        try pool.read { db in
            let rows = try Row.fetchCursor(db, sql: "SELECT * FROM playback_event ORDER BY played_at, id")
            while let row = try rows.next() { try lines.append(OpenFormat.Event(row)) }
        }
        return try lines.finish()
    }

    /// Lyrics live in the database; here each text is a file.
    private func exportLyrics(to directory: URL) throws -> (count: Int, bytes: Int64) {
        try pool.read { db in
            var written = (count: 0, bytes: Int64(0))
            let rows = try Row.fetchCursor(db, sql: """
                SELECT r.hash, r.ext, d.data FROM resource r JOIN resource_data d ON d.hash = r.hash WHERE r.hash IN (SELECT resource_hash FROM resource_link)
                """)
            while let row = try rows.next() {
                let data: Data = row["data"]
                try data.write(to: directory.appendingPathComponent(OpenFormat.fileName(row["hash"], row["ext"])))
                written = (written.count + 1, written.bytes + Int64(data.count))
            }
            return written
        }
    }

    private struct ExportFile {
        var source: URL?
        var path: String
        var name: String
        /// Set for a song's own file.
        var assetID: String?
    }

    private func exportFiles(includesAudio: Bool, sources: [String: URL]) throws -> [ExportFile] {
        try pool.read { db in try self.exportFiles(db, includesAudio: includesAudio, sources: sources) }
    }

    private func exportFiles(_ db: Database, includesAudio: Bool, sources: [String: URL]) throws -> [ExportFile] {
        var files = try Row.fetchAll(db, sql: """
            SELECT hash, ext, original_file_name FROM resource WHERE storage = 'file' AND hash IN (SELECT resource_hash FROM resource_link) ORDER BY hash
            """).map { row -> ExportFile in
            let name = OpenFormat.fileName(row["hash"], row["ext"])
            return ExportFile(source: artwork.url(hash: row["hash"], ext: row["ext"]), path: OpenFormat.resourcePath(row["hash"], row["ext"]), name: row["original_file_name"] ?? name)
        }
        files += try Row.fetchAll(db, sql: "SELECT hash, ext FROM motion_artwork WHERE hash IN (SELECT motion_hash FROM motion_link) ORDER BY hash").map { row in
            let name = OpenFormat.fileName(row["hash"], row["ext"])
            return ExportFile(source: motion.url(hash: row["hash"], ext: row["ext"]), path: OpenFormat.motionPath(row["hash"], row["ext"]), name: name)
        }
        guard includesAudio else { return files }
        func place(_ managed: String?, _ source: String?, _ relative: String?, _ known: String?) -> URL? {
            if let managed { return rootURL.appendingPathComponent("Media/" + managed) }
            if let source, let root = sources[source] { return relative.map { $0.isEmpty ? root : root.appendingPathComponent($0) } ?? root }
            return known.map { URL(fileURLWithPath: $0) }
        }
        for row in try Row.fetchAll(db, sql: """
            SELECT a.id, a.original_file_name, l.managed_path, l.source_id, l.relative_path, l.last_known_path
            FROM media_asset a JOIN media_location l ON l.media_asset_id = a.id AND l.is_primary = 1 AND l.kind != 'remote' WHERE a.id IN (SELECT media_asset_id FROM track) ORDER BY a.id
            """) {
            let name: String = row["original_file_name"]
            let url = place(row["managed_path"], row["source_id"], row["relative_path"], row["last_known_path"])
            files.append(ExportFile(source: url, path: "audio/" + OpenFormat.audioName(row["id"], url ?? URL(fileURLWithPath: name)), name: name, assetID: row["id"]))
        }
        for row in try Row.fetchAll(db, sql: "SELECT * FROM media_companion WHERE media_asset_id IN (SELECT media_asset_id FROM track) ORDER BY media_asset_id, role") {
            guard let url = place(row["managed_path"], row["source_id"], row["relative_path"], nil) else { continue }
            files.append(ExportFile(source: url, path: "audio/" + OpenFormat.audioName(row["media_asset_id"], url), name: url.lastPathComponent))
        }
        return files
    }
}

/// The exported documents. Times are ISO 8601; durations are seconds.
enum OpenFormat {
    struct Library: Encodable {
        struct Source: Encodable { var id: String, name: String, kind: String }
        var format = "muci-library"
        var version = 1
        var id: String
        var name: String
        var mode: String
        var exportedAt = Date()
        var includesAudio: Bool
        var sources: [Source]

        init(_ library: Row, sources: [Row], includesAudio: Bool) {
            id = library["id"]
            name = library["display_name"]
            mode = library["mode"]
            self.includesAudio = includesAudio
            self.sources = sources.map { Source(id: $0["id"], name: $0["display_name"], kind: $0["kind"]) }
        }
    }

    struct Track: Encodable {
        struct Credit: Encodable { var artistID: String, name: String, role: String }
        struct Place: Encodable { var path: String, sourceID: String? }
        struct Segment: Encodable { var index: Int, start: Double, duration: Double, area: String? }
        struct Lyrics: Encodable { var format: String, file: String, source: String }
        struct Motion: Encodable { var variant: String, file: String, loopStart: Double?, loopDuration: Double? }
        struct Value: Encodable { var field: String, value: JSONValue, origin: String, provider: String?, chosenByUser: Bool }
        struct Audio: Encodable {
            var id: String, fileName: String, format: String?, codec: String?, bitrateKbps: Int?, sampleRate: Double?, bitDepth: Int?, channels: Int?
            var isLossless: Bool?, bytes: Int64
            /// The copy in this export.
            var file: String?
        }
        struct Stats: Encodable {
            var like: String, playCount: Int, completePlayCount: Int, skipCount: Int, quickSkipCount: Int, playedSeconds: Double
            var lastPlayedAt: Date?, lastCompletedAt: Date?, lastSkippedAt: Date?, likeChangedAt: Date?
        }

        var id: String, title: String, artist: String, album: String, albumID: String?, albumArtist: String?
        var trackNumber: Int?, discNumber: Int?, releaseDate: String?, genreTags: [String], language: String, labelOrCompany: String, description: String
        var duration: Double, addedAt: Date, importedAt: Date?, importedFrom: String?, lyricsOffset: Double, qqMusicSongMid: String?, musicBrainzReleaseID: String?
        var credits: [Credit], playlistIDs: [String], availability: String, audio: Audio, segment: Segment?, locations: [Place]
        var artwork: String?, lyrics: [Lyrics], motion: [Motion], stats: Stats
        /// Every recorded value with its source; the fields above show the chosen ones.
        var values: [Value]

        init(_ track: TrackRecord, _ extras: TrackExtras, audioFile: String?) {
            id = track.id
            (title, artist, album, albumID, albumArtist) = (track.title, track.artist, track.album, track.albumID, track.albumArtist)
            (trackNumber, discNumber, releaseDate, genreTags) = (track.trackNumber, track.discNumber, track.releaseDate, track.genreTags)
            (language, labelOrCompany, description) = (track.language, track.labelOrCompany, track.description)
            duration = Double(track.durationMs) / 1000
            addedAt = OpenFormat.date(track.addedAt)
            importedAt = track.importedAt.map(OpenFormat.date)
            importedFrom = extras.origins[track.id]
            lyricsOffset = Double(track.lyricsOffsetMs) / 1000
            (qqMusicSongMid, musicBrainzReleaseID) = (track.qqMusicSongMid, track.musicBrainzReleaseID)
            credits = track.credits.map { Credit(artistID: $0.artistID, name: $0.name, role: $0.role) }
            (playlistIDs, availability) = (track.playlistIDs, track.availability)
            audio = Audio(id: track.assetID, fileName: track.originalFileName, format: track.format, codec: track.codec, bitrateKbps: track.bitrate,
                          sampleRate: track.sampleRate, bitDepth: track.bitDepth, channels: track.channels, isLossless: track.isLossless, bytes: track.byteSize, file: audioFile)
            segment = extras.segments[track.id]
            locations = track.locations.map { Place(path: $0.managedPath ?? $0.relativePath ?? ($0.lastKnownPath ?? ""), sourceID: $0.sourceID) }
            artwork = track.artworkHash.map { OpenFormat.resourcePath($0, track.artworkExt ?? "") }
            lyrics = extras.lyrics[track.id] ?? []
            motion = extras.motion[track.id] ?? []
            values = extras.values[track.id] ?? []
            let played = track.stats
            stats = Stats(like: played.like.rawValue, playCount: played.playCount, completePlayCount: played.completePlayCount, skipCount: played.skipCount,
                          quickSkipCount: played.quickSkipCount, playedSeconds: Double(played.totalPlayedMs) / 1000,
                          lastPlayedAt: played.lastPlayedAt.map(OpenFormat.date), lastCompletedAt: played.lastCompletedAt.map(OpenFormat.date),
                          lastSkippedAt: played.lastSkippedAt.map(OpenFormat.date), likeChangedAt: played.likeChangedAt.map(OpenFormat.date))
        }
    }

    struct TrackExtras {
        var segments: [String: Track.Segment] = [:]
        var lyrics: [String: [Track.Lyrics]] = [:]
        var motion: [String: [Track.Motion]] = [:]
        var values: [String: [Track.Value]] = [:]
        /// Where the file was that was copied into the library.
        var origins: [String: String] = [:]

        init(_ db: Database, _ ids: [String]) throws {
            let json: StatementArguments = [EffectiveMetadata.jsonArray(ids)]
            let wanted = "IN (SELECT value FROM json_each(?))"
            for row in try Row.fetchAll(db, sql: """
                SELECT id, segment_index, segment_start, segment_length, segment_timescale, segment_area FROM track WHERE id \(wanted) AND segment_index IS NOT NULL
                """, arguments: json) {
                let scale = Double(max(row["segment_timescale"] as Int64? ?? 1, 1))
                segments[row["id"]] = Track.Segment(index: row["segment_index"], start: Double(row["segment_start"] as Int64) / scale,
                                                    duration: Double(row["segment_length"] as Int64? ?? 0) / scale, area: row["segment_area"])
            }
            for row in try Row.fetchAll(db, sql: """
                SELECT id, json_extract(import_fingerprint, '$.path') AS path FROM track WHERE id \(wanted) AND json_valid(import_fingerprint)
                """, arguments: json) {
                origins[row["id"]] = row["path"]
            }
            for row in try Row.fetchAll(db, sql: """
                SELECT l.owner_id, l.role, l.origin, r.hash, r.ext FROM resource_link l JOIN resource r ON r.hash = l.resource_hash
                WHERE l.owner_type = 'track' AND l.owner_id \(wanted) AND l.role LIKE 'lyrics.%' ORDER BY l.owner_id, l.role
                """, arguments: json) {
                lyrics[row["owner_id"], default: []].append(Track.Lyrics(
                    format: String((row["role"] as String).dropFirst("lyrics.".count)), file: OpenFormat.resourcePath(row["hash"], row["ext"]), source: row["origin"]))
            }
            for row in try Row.fetchAll(db, sql: """
                SELECT l.*, m.ext FROM motion_link l JOIN motion_artwork m ON m.hash = l.motion_hash
                WHERE l.owner_type = 'track' AND l.owner_id \(wanted) ORDER BY l.owner_id, l.variant
                """, arguments: json) {
                motion[row["owner_id"], default: []].append(Track.Motion(
                    variant: row["variant"], file: OpenFormat.motionPath(row["motion_hash"], row["ext"]),
                    loopStart: (row["loop_start_ms"] as Int64?).map { Double($0) / 1000 }, loopDuration: (row["loop_duration_ms"] as Int64?).map { Double($0) / 1000 }))
            }
            for row in try Row.fetchAll(db, sql: """
                SELECT entity_id, field, value, origin, provider, selected_by FROM metadata_value
                WHERE entity_type = 'track' AND entity_id \(wanted) ORDER BY entity_id, field, selected_by DESC, origin, provider
                """, arguments: json) {
                let provider: String = row["provider"]
                values[row["entity_id"], default: []].append(Track.Value(
                    field: row["field"], value: JSONValue(row["value"]), origin: row["origin"], provider: provider.isEmpty ? nil : provider,
                    chosenByUser: (row["selected_by"] as String) == "user"))
            }
        }
    }

    struct Artist: Encodable {
        var id: String, name: String, canonicalName: String, foreignName: String, region: String, description: String, genreTags: [String]
        var qqMusicSingerMid: String?, artwork: String?

        init(_ artist: ArtistRecord) {
            (id, name, canonicalName, foreignName) = (artist.id, artist.displayName, artist.canonicalName, artist.foreignName)
            (region, description, genreTags, qqMusicSingerMid) = (artist.region, artist.description, artist.genreTags, artist.qqMusicSingerMid)
            artwork = artist.artworkHash.map { OpenFormat.resourcePath($0, artist.artworkExt ?? "") }
        }
    }

    struct Album: Encodable {
        var id: String, title: String, artist: String, year: Int?, releaseDate: String?, type: String, description: String, genreTags: [String]
        var language: String, labelOrCompany: String, qqMusicAlbumMid: String?, artwork: String?, loudnessUnified: Bool?

        init(_ album: AlbumRecord) {
            (id, title, artist, year, releaseDate) = (album.id, album.title, album.artist, album.year, album.releaseDate)
            (type, description, genreTags) = (album.albumType, album.description, album.genreTags)
            (language, labelOrCompany, qqMusicAlbumMid, loudnessUnified) = (album.language, album.labelOrCompany, album.qqMusicAlbumMid, album.loudnessUnified)
            artwork = album.artworkHash.map { OpenFormat.resourcePath($0, album.artworkExt ?? "") }
        }
    }

    struct Playlist: Encodable {
        var id: String, name: String, description: String, createdAt: Date?, updatedAt: Date?, artwork: String?, trackIDs: [String]

        init(_ playlist: PlaylistRecord, trackIDs: [String]) {
            (id, name, description) = (playlist.id, playlist.name, playlist.description ?? "")
            createdAt = playlist.createdAt.map(OpenFormat.date)
            updatedAt = playlist.updatedAt.map(OpenFormat.date)
            artwork = playlist.artworkHash.map { OpenFormat.resourcePath($0, playlist.artworkExt ?? "") }
            self.trackIDs = trackIDs
        }
    }

    struct Event: Encodable {
        var id: String?, trackID: String?, playedAt: Date, playedSeconds: Double?, duration: Double?, title: String?, artist: String?, album: String?, outcome: String?
        var endedAt: Date?, startReason: String?, endReason: String?, orderMode: String?, placement: String?, queueSource: String?
        var endPosition: Double?, furthestPosition: Double?, seeked: Bool?, utcOffsetSeconds: Int?, serverID: String?, serverItemID: String?

        init(_ row: Row) {
            (id, trackID) = (row["event_uuid"], row["track_id"])
            playedAt = OpenFormat.date(row["played_at"])
            playedSeconds = (row["played_ms"] as Int64?).map { Double($0) / 1000 }
            duration = (row["duration_ms"] as Int64?).map { Double($0) / 1000 }
            (title, artist, album, outcome) = (row["title"], row["artist"], row["album"], row["outcome"])
            let details = PlaybackEventDetails(row: row)
            endedAt = details.endedAt.map { OpenFormat.date($0) }
            (startReason, endReason, orderMode) = (details.startReason, details.endReason, details.orderMode)
            (placement, queueSource) = (details.placement, details.queueSource)
            endPosition = details.endPositionMs.map { Double($0) / 1000 }
            furthestPosition = details.furthestMs.map { Double($0) / 1000 }
            (seeked, utcOffsetSeconds) = (details.seeked, details.utcOffsetSeconds)
            (serverID, serverItemID) = (details.remote?.serverID, details.remote?.itemID)
        }
    }

    /// A stored value as JSON; lists are stored as JSON text already.
    struct JSONValue: Encodable {
        let value: DatabaseValue
        init(_ value: DatabaseValue) { self.value = value }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            switch value.storage {
            case .null: try container.encodeNil()
            case .int64(let number): try container.encode(number)
            case .double(let number): try container.encode(number)
            case .blob(let data): try container.encode(data)
            case .string(let text):
                if text.hasPrefix("["), let list = try? JSONDecoder().decode([String].self, from: Data(text.utf8)) { try container.encode(list) } else { try container.encode(text) }
            }
        }
    }

    /// One JSON document per line, written as it comes.
    final class Lines {
        private let handle: FileHandle
        private let encoder = OpenFormat.encoder()
        private var bytes: Int64 = 0

        init(_ url: URL) throws {
            try Data().write(to: url)
            handle = try FileHandle(forWritingTo: url)
        }

        func append(_ value: some Encodable) throws {
            var line = try encoder.encode(value)
            line.append(UInt8(ascii: "\n"))
            try handle.write(contentsOf: line)
            bytes += Int64(line.count)
        }

        func finish() throws -> Int64 {
            try handle.close()
            return bytes
        }
    }

    static func encoder(pretty: Bool = false) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = pretty ? [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted] : [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    static func write(_ value: some Encodable, to url: URL) throws -> Int64 {
        let data = try encoder(pretty: true).encode(value)
        try data.write(to: url)
        return Int64(data.count)
    }

    static func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }
    /// Paths from the export's own folder.
    static func resourcePath(_ hash: String, _ ext: String) -> String { "resources/" + fileName(hash, ext) }
    static func motionPath(_ hash: String, _ ext: String) -> String { "motion/" + fileName(hash, ext) }

    static func fileName(_ hash: String, _ ext: String) -> String { ext.isEmpty ? hash : "\(hash).\(ext)" }

    static func audioName(_ asset: String, _ url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        return ext.isEmpty ? asset : "\(asset).\(ext)"
    }

    /// A clone where the disk can make one.
    static func copy(_ source: URL, to destination: URL) throws -> Int64 {
        try FileManager.default.copyItem(at: source, to: destination)
        return Int64(try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
    }
}
