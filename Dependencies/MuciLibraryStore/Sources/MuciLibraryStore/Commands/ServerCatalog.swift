import Foundation
import GRDB

/// A song as its server lists it.
public struct ServerSong: Sendable, Equatable {
    /// The server's own ID.
    public var id: String
    public var title: String
    public var artists: [String]
    public var album: String?
    public var albumArtists: [String]
    public var milliseconds: Int64
    public var trackNumber: Int?
    public var discNumber: Int?
    public var year: Int?
    public var genre: String?
    public var audio: ImportedAudio
    public var bytes: Int64

    public init(id: String, title: String, artists: [String] = [], album: String? = nil, albumArtists: [String] = [], milliseconds: Int64 = 0,
                trackNumber: Int? = nil, discNumber: Int? = nil, year: Int? = nil, genre: String? = nil,
                audio: ImportedAudio = ImportedAudio(), bytes: Int64 = 0) {
        self.id = id
        self.title = title
        self.artists = artists
        self.album = album
        self.albumArtists = albumArtists
        self.milliseconds = milliseconds
        self.trackNumber = trackNumber
        self.discNumber = discNumber
        self.year = year
        self.genre = genre
        self.audio = audio
        self.bytes = bytes
    }

    /// The name a downloaded file would have; its ending tells the format.
    var fileName: String { audio.format.map { "\(title).\($0)" } ?? title }

    /// What the server read from the file's tags.
    var values: [MetadataField: FieldValue] {
        var values: [MetadataField: FieldValue] = [.title: .text(title)]
        if !artists.isEmpty { values[.artist] = .text(artists.joined(separator: "、")) }
        if let album { values[.album] = .text(album) }
        if !albumArtists.isEmpty { values[.albumArtist] = .text(albumArtists.joined(separator: "、")) }
        if let trackNumber { values[.trackNumber] = .integer(Int64(trackNumber)) }
        if let discNumber { values[.discNumber] = .integer(Int64(discNumber)) }
        if let year { values[.releaseYear] = .integer(Int64(year)) }
        if let genre { values[.genreTags] = .textList([genre]) }
        return values
    }
}

public struct ServerOverview: Sendable, Equatable, Identifiable {
    public var server: ServerRecord
    /// Songs in the library that the server still has.
    public var songs: Int
    /// When its list was last read to the end, in milliseconds since 1970.
    public var indexedAt: Int64?
    public var id: String { server.id }
}

extension LibraryStore {
    public func serverOverviews() throws -> Snapshot<[ServerOverview]> {
        try snapshot { db in
            let songs = try Row.fetchAll(db, sql: """
                SELECT server_id, count(*) AS n FROM media_location WHERE server_id IS NOT NULL AND availability = 'available' GROUP BY server_id
                """).reduce(into: [String: Int]()) { $0[$1["server_id"]] = $1["n"] }
            let times = try Row.fetchAll(db, sql: "SELECT id, indexed_at FROM server WHERE indexed_at IS NOT NULL")
                .reduce(into: [String: Int64]()) { $0[$1["id"]] = $1["indexed_at"] }
            return try Self.servers(db).map { ServerOverview(server: $0, songs: songs[$0.id] ?? 0, indexedAt: times[$0.id]) }
        }
    }

    /// Whether a list is likely another server's: the library knows songs of
    /// this server and the list has none of them.
    public func isForeignCatalog(_ songs: [String], server: String) throws -> Bool {
        try pool.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM media_location WHERE server_id = ?1)
                  AND NOT EXISTS (SELECT 1 FROM media_location WHERE server_id = ?1 AND remote_item_id IN (SELECT value FROM json_each(?2)))
                """, arguments: [server, EffectiveMetadata.jsonArray(songs)]) ?? false
        }
    }

    /// Brings one page of a server's list into the library. A known song keeps
    /// its identity and everything the user decided about it; one the user
    /// removed stays out.
    @discardableResult
    public func putServerSongs(_ songs: [ServerSong], server: String) async throws -> LibraryChangeBatch? {
        try await perform { db, context in
            guard try Bool.fetchOne(db, sql: "SELECT 1 FROM server WHERE id = ?", arguments: [server]) == true else {
                throw CommandError.notFound(server)
            }
            let listed = EffectiveMetadata.jsonArray(songs.map(\.id))
            var skipped = Set(try String.fetchAll(db, sql: """
                SELECT remote_item_id FROM server_removed_item WHERE server_id = ? AND remote_item_id IN (SELECT value FROM json_each(?))
                """, arguments: [server, listed]))
            let known = try Row.fetchAll(db, sql: """
                SELECT ml.remote_item_id, ml.media_asset_id, t.id FROM media_location ml JOIN track t ON t.media_asset_id = ml.media_asset_id
                WHERE ml.server_id = ? AND ml.remote_item_id IN (SELECT value FROM json_each(?))
                """, arguments: [server, listed]).reduce(into: [String: (track: String, asset: String)]()) {
                    $0[$1["remote_item_id"]] = ($1["id"], $1["media_asset_id"])
                }
            let stored = try Self.serverValues(db, server: server, tracks: known.values.map { $0.track })
            for song in songs where skipped.insert(song.id).inserted {
                if let place = known[song.id] {
                    try self.update(db, song, track: place.track, asset: place.asset, server: server, stored: stored[place.track] ?? [:], context: &context)
                } else {
                    try self.insert(db, song, server: server, context: &context)
                }
            }
        }
    }

    /// The list was read to its end: songs it no longer has cannot be played,
    /// but stay with their plays and playlists in case they return. An empty
    /// list is not taken as a reason to give up every song.
    public func finishServerCatalog(_ server: String, listed: Set<String>) async throws {
        _ = try await perform { db, context in
            try db.execute(sql: "UPDATE server SET indexed_at = ? WHERE id = ?", arguments: [context.now, server])
            guard db.changesCount > 0 else { throw CommandError.notFound(server) }
            context.batch.sources.insert(server)
            guard !listed.isEmpty else { return }
            let gone = try Row.fetchAll(db, sql: "SELECT media_asset_id, remote_item_id FROM media_location WHERE server_id = ? AND availability = 'available'",
                                        arguments: [server]).filter { !listed.contains($0["remote_item_id"]) }.map { $0["media_asset_id"] as String }
            try Self.setServerAvailability(db, "missing", assets: gone, context: &context)
        }
    }

    /// Takes a server out with all its songs. Their plays stay in the history.
    public func removeServer(_ id: String) async throws {
        _ = try await perform(durable: true) { db, context in
            let tracks = try String.fetchAll(db, sql: """
                SELECT t.id FROM track t JOIN media_location ml ON ml.media_asset_id = t.media_asset_id WHERE ml.server_id = ?
                """, arguments: [id])
            try self.removeTracks(db, tracks, ignoring: false, context: &context)
            try db.execute(sql: "DELETE FROM server WHERE id = ?", arguments: [id])
            guard db.changesCount > 0 else { throw CommandError.notFound(id) }
            context.batch.sources.insert(id)
        }
    }

    // MARK: One song

    private func insert(_ db: Database, _ song: ServerSong, server: String, context: inout CommandContext) throws {
        let asset = UUID().uuidString, audio = song.audio
        try db.cachedStatement(sql: """
            INSERT INTO media_asset (id, kind, original_file_name, format, bitrate, sample_rate, bit_depth, channels, is_lossless, byte_size)
            VALUES (?, 'file', ?, ?, ?, ?, ?, ?, ?, ?)
            """).execute(arguments: [asset, song.fileName, audio.format, audio.bitrateKbps, audio.sampleRate, audio.bitDepth, audio.channels,
                                     audio.isLossless, song.bytes])
        // `size` counts what the library takes up on this Mac.
        try db.cachedStatement(sql: """
            INSERT INTO media_location (id, media_asset_id, kind, server_id, remote_item_id, is_primary, availability) VALUES (?, ?, 'remote', ?, ?, 1, 'available')
            """).execute(arguments: [UUID().uuidString, asset, server, song.id])
        let source = Self.source(of: song, server: server, at: context.now)
        let track = ImportedTrack(durationMs: song.milliseconds, values: song.values.map { ImportedValue($0.key, $0.value, source) },
                                  credits: song.artists)
        _ = try insertTracks(db, [track], asset: asset, origin: nil, context: &context)
    }

    private func update(_ db: Database, _ song: ServerSong, track: String, asset: String, server: String, stored: [String: DatabaseValue],
                        context: inout CommandContext) throws {
        let audio = song.audio
        try db.cachedStatement(sql: """
            UPDATE media_asset SET original_file_name = ?1, format = ?2, bitrate = ?3, sample_rate = ?4, bit_depth = ?5, channels = ?6, is_lossless = ?7, byte_size = ?8
            WHERE id = ?9 AND (original_file_name, format, bitrate, sample_rate, bit_depth, channels, is_lossless, byte_size) IS NOT (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
            """).execute(arguments: [song.fileName, audio.format, audio.bitrateKbps, audio.sampleRate, audio.bitDepth, audio.channels,
                                     audio.isLossless, song.bytes, asset])
        let hasNewAudio = db.changesCount > 0
        try db.cachedStatement(sql: "UPDATE track SET duration_ms = ?1, updated_seq = ?2 WHERE id = ?3 AND duration_ms != ?1")
            .execute(arguments: [song.milliseconds, context.seq, track])
        if hasNewAudio || db.changesCount > 0 { context.trackUpdated(track, [.display]) }
        try Self.setServerAvailability(db, "available", assets: [asset], context: &context)

        let values = song.values.reduce(into: [String: DatabaseValue]()) { $0[$1.key.rawValue] = $1.value.databaseValue }
        let changed = Set(values.keys).union(stored.keys).filter { values[$0] != stored[$0] }
        guard !changed.isEmpty else { return }
        try db.execute(sql: """
            DELETE FROM metadata_value WHERE entity_type = 'track' AND entity_id = ? AND origin = 'embedded' AND provider = ?
              AND field IN (SELECT value FROM json_each(?))
            """, arguments: [track, server, EffectiveMetadata.jsonArray(Array(changed))])
        let source = Self.source(of: song, server: server, at: context.now)
        var imported = ImportedTrack(id: track, durationMs: song.milliseconds, values: [])
        imported.values = song.values.filter { changed.contains($0.key.rawValue) }.map { ImportedValue($0.key, $0.value, source) }
        try putValues(db, imported)
        let before = try String.fetchOne(db, sql: "SELECT artist_display FROM track WHERE id = ?", arguments: [track])
        try applyTrackFields(db, ids: [track], touched: changed, context: &context)
        // The names one by one, unless the user's own artist is what shows.
        let after = try String.fetchOne(db, sql: "SELECT artist_display FROM track WHERE id = ?", arguments: [track])
        if after != before, after == song.artists.joined(separator: "、") {
            try putCredits(db, trackID: track, names: song.artists, context: &context)
        }
    }

    private static func source(of song: ServerSong, server: String, at time: Int64) -> ValueSource {
        ValueSource(origin: .embedded, userSelected: false, provider: server, providerItemID: song.id, recordedAt: time)
    }

    private static func serverValues(_ db: Database, server: String, tracks: [String]) throws -> [String: [String: DatabaseValue]] {
        try Row.fetchAll(db, sql: """
            SELECT entity_id, field, value FROM metadata_value
            WHERE entity_type = 'track' AND entity_id IN (SELECT value FROM json_each(?)) AND origin = 'embedded' AND provider = ?
            """, arguments: [EffectiveMetadata.jsonArray(tracks), server]).reduce(into: [:]) { result, row in
                let track: String = row["entity_id"], field: String = row["field"], value: DatabaseValue = row["value"]
                result[track, default: [:]][field] = value
            }
    }

    private static func setServerAvailability(_ db: Database, _ state: String, assets: [String], context: inout CommandContext) throws {
        guard !assets.isEmpty else { return }
        let list = EffectiveMetadata.jsonArray(assets)
        try db.execute(sql: """
            UPDATE media_location SET availability = ?1 WHERE kind = 'remote' AND availability != ?1 AND media_asset_id IN (SELECT value FROM json_each(?2))
            """, arguments: [state, list])
        guard db.changesCount > 0 else { return }
        for id in try String.fetchAll(db, sql: """
            UPDATE track SET availability = ?1, updated_seq = ?2 WHERE availability != ?1 AND media_asset_id IN (SELECT value FROM json_each(?3)) RETURNING id
            """, arguments: [state, context.seq, list]) {
            context.trackUpdated(id, [.display])
            context.batch.media.insert(id)
        }
    }
}
