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
    /// Names its cover on the server.
    public var artworkID: String?

    public init(id: String, title: String, artists: [String] = [], album: String? = nil, albumArtists: [String] = [], milliseconds: Int64 = 0,
                trackNumber: Int? = nil, discNumber: Int? = nil, year: Int? = nil, genre: String? = nil,
                audio: ImportedAudio = ImportedAudio(), bytes: Int64 = 0, artworkID: String? = nil) {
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
        self.artworkID = artworkID
    }

    private var hasTitle: Bool { !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// The name a downloaded file would have; its ending tells the format.
    /// A song without a title is shown by it.
    var fileName: String {
        let name = hasTitle ? title : LibraryText.unknownTitle
        return audio.format.map { "\(name).\($0)" } ?? name
    }

    /// What the server read from the file's tags.
    var values: [MetadataField: FieldValue] {
        var values: [MetadataField: FieldValue] = [:]
        if hasTitle { values[.title] = .text(title) }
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
    /// Songs in the library that the server no longer has.
    public var gone = 0
    /// Songs whose file is kept here.
    public var downloaded = 0
    public var id: String { server.id }
}

/// A cover on a server and the songs that lack it.
public struct ServerArtwork: Sendable, Equatable {
    public var id: String
    public var trackIDs: [String]
}

/// A song as a server knows it.
public struct ServerItem: Sendable, Equatable {
    public var serverID: String
    public var itemID: String
    public var artworkID: String?
}

extension LibraryStore {
    public func serverOverviews() throws -> Snapshot<[ServerOverview]> {
        try snapshot { db in
            let songs = try Row.fetchAll(db, sql: """
                SELECT server_id, count(*) AS n FROM media_location WHERE server_id IS NOT NULL AND availability = 'available' GROUP BY server_id
                """).reduce(into: [String: Int]()) { $0[$1["server_id"]] = $1["n"] }
            let times = try Row.fetchAll(db, sql: "SELECT id, indexed_at FROM server WHERE indexed_at IS NOT NULL")
                .reduce(into: [String: Int64]()) { $0[$1["id"]] = $1["indexed_at"] }
            func counts(_ sql: String) throws -> [String: Int] {
                try Row.fetchAll(db, sql: sql).reduce(into: [:]) { $0[$1["server_id"]] = $1["n"] }
            }
            let gone = try counts("SELECT server_id, count(*) AS n FROM media_location WHERE server_id IS NOT NULL AND availability = 'missing' GROUP BY server_id")
            let downloaded = try counts("SELECT server_id, count(*) AS n FROM server_download WHERE file_name IS NOT NULL GROUP BY server_id")
            return try Self.servers(db).map {
                ServerOverview(server: $0, songs: songs[$0.id] ?? 0, indexedAt: times[$0.id], gone: gone[$0.id] ?? 0, downloaded: downloaded[$0.id] ?? 0)
            }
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

    /// Whether `listed` lacks songs that `finishServerCatalog` would then mark
    /// or remove. A list that changed while it was read page by page lacks
    /// songs the server still has, so it is to be read again first.
    public func lacksServerSongs(_ server: String, listed: Set<String>, removesGone: Bool) throws -> Bool {
        guard !listed.isEmpty else { return false }
        return try pool.read { db in
            try String.fetchAll(db, sql: "SELECT remote_item_id FROM media_location WHERE server_id = ? AND (availability = 'available' OR ?)",
                                arguments: [server, removesGone]).contains { !listed.contains($0) }
        }
    }

    /// The list was read to its end: songs it no longer has cannot be played,
    /// but stay with their plays and playlists in case they return. An empty
    /// list is not taken as a reason to give up every song. `removesGone`:
    /// those an earlier list already lacked leave the library, unless there
    /// are so many that the server is more likely missing a disk.
    public func finishServerCatalog(_ server: String, listed: Set<String>, removesGone: Bool = false) async throws {
        _ = try await perform { db, context in
            let readBefore = try Int64.fetchOne(db, sql: "SELECT indexed_at FROM server WHERE id = ?", arguments: [server])
            try db.execute(sql: "UPDATE server SET indexed_at = ? WHERE id = ?", arguments: [context.now, server])
            guard db.changesCount > 0 else { throw CommandError.notFound(server) }
            context.batch.sources.insert(server)
            try self.returnPlays(db, server: server, context: &context)
            guard !listed.isEmpty else { return }
            let goneBefore = removesGone ? try Self.goneSongs(db, server: server) : []
            var gone = try Row.fetchAll(db, sql: "SELECT media_asset_id, remote_item_id FROM media_location WHERE server_id = ? AND availability = 'available'",
                                        arguments: [server]).filter { !listed.contains($0["remote_item_id"]) }.map { $0["media_asset_id"] as String }
            if let readBefore, !gone.isEmpty {
                let returned = try self.followRenamed(db, gone: gone, server: server, since: readBefore, context: &context)
                gone.removeAll { returned.contains($0) }
            }
            try Self.setServerAvailability(db, "missing", assets: gone, context: &context)
            guard !goneBefore.isEmpty, goneBefore.count <= max(Self.goneAtOnce, listed.count) else { return }
            try self.removeTracks(db, goneBefore, ignoring: false, context: &context)
        }
    }

    private static let goneAtOnce = 20

    /// Plays of a song that was not here belong to it once it is: another
    /// device told of them first, or the song had left.
    private func returnPlays(_ db: Database, server: String, context: inout CommandContext) throws {
        let songs = Set(try String.fetchAll(db, sql: """
            UPDATE playback_event SET track_id = t.id FROM media_location ml JOIN track t ON t.media_asset_id = ml.media_asset_id
            WHERE playback_event.track_id IS NULL AND playback_event.server_id = ?1 AND ml.server_id = ?1 AND ml.remote_item_id = playback_event.remote_item_id
            RETURNING track_id
            """, arguments: [server]))
        guard !songs.isEmpty else { return }
        context.batch.history = true
        context.batch.stats.formUnion(try ListeningScore.refresh(db, Array(songs)))
    }

    // MARK: Songs under a new ID

    /// A server may give a song another ID once its tags are corrected. When
    /// one song left and one came with the same length and nearly the same
    /// name, the library's song goes on with the new file and keeps its
    /// plays, playlists, lyrics and everything else. Returns the files it let go.
    private func followRenamed(_ db: Database, gone: [String], server: String, since: Int64, context: inout CommandContext) throws -> Set<String> {
        // The server's own names, not what the user made of them.
        func songs(_ condition: String, _ arguments: StatementArguments) throws -> [RenamedSong] {
            try Row.fetchAll(db, sql: """
                SELECT t.id, t.media_asset_id, t.duration_ms, ml.remote_item_id,
                  (SELECT value FROM metadata_value WHERE entity_type = 'track' AND entity_id = t.id AND field = 'title' AND origin = 'embedded' AND provider = ml.server_id) AS title,
                  (SELECT value FROM metadata_value WHERE entity_type = 'track' AND entity_id = t.id AND field = 'artist' AND origin = 'embedded' AND provider = ml.server_id) AS artist
                FROM media_location ml JOIN track t ON t.media_asset_id = ml.media_asset_id WHERE \(condition)
                """, arguments: arguments).compactMap { RenamedSong($0) }
        }
        let old = try songs("ml.media_asset_id IN (SELECT value FROM json_each(?))", [EffectiveMetadata.jsonArray(gone)])
        // Songs the user has already done something with stay as they are.
        let new = try songs("""
            ml.server_id = ? AND ml.availability = 'available' AND t.added_at >= ? AND ml.media_asset_id NOT IN (SELECT value FROM json_each(?))
              AND NOT EXISTS (SELECT 1 FROM playlist_entry WHERE track_id = t.id)
              AND NOT EXISTS (SELECT 1 FROM playback_event WHERE track_id = t.id)
              AND NOT EXISTS (SELECT 1 FROM track_stats WHERE track_id = t.id AND like_state != 'none')
              AND NOT EXISTS (SELECT 1 FROM metadata_value WHERE entity_type = 'track' AND entity_id = t.id AND selected_by = 'user')
              AND NOT EXISTS (SELECT 1 FROM resource_link WHERE owner_type = 'track' AND owner_id = t.id AND selected_by = 'user')
            """, [server, since, EffectiveMetadata.jsonArray(gone)])
        guard !old.isEmpty, !new.isEmpty else { return [] }
        var returned: Set<String> = []
        for (song, next) in RenamedSong.pairs(old, new) {
            try follow(db, song, to: next, server: server, context: &context)
            returned.insert(song.asset)
        }
        return returned
    }

    private func follow(_ db: Database, _ song: RenamedSong, to next: RenamedSong, server: String, context: inout CommandContext) throws {
        // What waits for the server, or was agreed with it, goes by the new ID.
        // Whether the server still has the like is asked anew.
        try db.execute(sql: "UPDATE OR REPLACE server_like SET remote_item_id = ?, liked = NULL WHERE server_id = ? AND remote_item_id = ?",
                       arguments: [next.item, server, song.item])
        for table in ["server_play", "server_download"] {
            try db.execute(sql: "UPDATE OR REPLACE \(table) SET remote_item_id = ? WHERE server_id = ? AND remote_item_id = ?",
                           arguments: [next.item, server, song.item])
        }
        for list in ["items", "shown"] {
            try db.execute(sql: """
                UPDATE server_playlist SET \(list) = (
                  SELECT json_group_array(item) FROM (SELECT CASE value WHEN ?1 THEN ?2 ELSE value END AS item FROM json_each(\(list)) ORDER BY key))
                WHERE server_id = ?3 AND EXISTS (SELECT 1 FROM json_each(\(list)) WHERE value = ?1)
                """, arguments: [song.item, next.item, server])
        }

        // The two change files; the new entry then leaves with the old one.
        try db.execute(sql: "UPDATE track SET media_asset_id = ?, duration_ms = ?, updated_seq = ? WHERE id = ?",
                       arguments: [next.asset, next.milliseconds, context.seq, song.id])
        try db.execute(sql: "UPDATE track SET media_asset_id = ? WHERE id = ?", arguments: [song.asset, next.id])
        context.trackUpdated(song.id, [.display])
        context.batch.media.insert(song.id)

        let embedded = "entity_type = 'track' AND entity_id = ? AND origin = 'embedded' AND provider = ?"
        let fields = Set(try String.fetchAll(db, sql: "DELETE FROM metadata_value WHERE \(embedded) RETURNING field", arguments: [song.id, server]))
            .union(try String.fetchAll(db, sql: "UPDATE metadata_value SET entity_id = ? WHERE \(embedded) RETURNING field", arguments: [song.id, next.id, server]))
        let names = try String.fetchAll(db, sql: "SELECT credited_name FROM track_artist WHERE track_id = ? AND role = 'primary' ORDER BY position", arguments: [next.id])
        let shown = "SELECT artist_display FROM track WHERE id = ?"
        let before = try String.fetchOne(db, sql: shown, arguments: [song.id])
        try applyTrackFields(db, ids: [song.id], touched: fields, context: &context)
        // As with any change of the server's artists.
        let after = try String.fetchOne(db, sql: shown, arguments: [song.id])
        if after != before, after == names.joined(separator: "、") { try putCredits(db, trackID: song.id, names: names, context: &context) }
        try removeTracks(db, [next.id], ignoring: false, context: &context)
    }

    /// Takes a server out with all its songs and playlists. Their plays stay in the history.
    public func removeServer(_ id: String) async throws {
        _ = try await perform(durable: true) { db, context in
            for playlist in try String.fetchAll(db, sql: "SELECT playlist_id FROM server_playlist WHERE server_id = ?", arguments: [id]) {
                try self.deletePlaylist(db, playlist, context: &context)
            }
            let tracks = try String.fetchAll(db, sql: """
                SELECT t.id FROM track t JOIN media_location ml ON ml.media_asset_id = t.media_asset_id WHERE ml.server_id = ?
                """, arguments: [id])
            try self.removeTracks(db, tracks, ignoring: false, context: &context)
            try db.execute(sql: "DELETE FROM server WHERE id = ?", arguments: [id])
            guard db.changesCount > 0 else { throw CommandError.notFound(id) }
            context.batch.sources.insert(id)
        }
    }

    /// The song turned out to be this long when it was opened. Kept over what
    /// the server lists until it has another file; small differences are
    /// only rounding or estimates.
    public func serverSongMeasured(_ track: String, milliseconds: Int64) async throws {
        _ = try await perform { db, context in
            guard milliseconds > 0, let row = try Row.fetchOne(db, sql: """
                SELECT t.duration_ms, t.media_asset_id FROM track t JOIN media_location ml ON ml.media_asset_id = t.media_asset_id
                WHERE t.id = ? AND ml.kind = 'remote'
                """, arguments: [track]) else { return }
            let listed: Int64 = row["duration_ms"], asset: String = row["media_asset_id"]
            guard abs(milliseconds - listed) > max(3_000, milliseconds / 10) else { return }
            try db.execute(sql: "UPDATE media_location SET measured_ms = ? WHERE media_asset_id = ? AND kind = 'remote'", arguments: [milliseconds, asset])
            try db.execute(sql: "UPDATE track SET duration_ms = ?, updated_seq = ? WHERE id = ?", arguments: [milliseconds, context.seq, track])
            context.trackUpdated(track, [.display])
        }
    }

    // MARK: Covers and lyrics

    /// Covers the server has for songs without one, a whole album under that
    /// of its first song, the same on every Mac. Songs of no known album each have their own. Songs whose cover the user took away are left out.
    public func missingServerArtwork(_ server: String) throws -> [ServerArtwork] {
        try pool.read { db in
            var order: [String] = [], found: [String: ServerArtwork] = [:]
            for row in try Row.fetchAll(db, sql: """
                WITH song AS (
                  SELECT t.id, t.album_id, t.album_title, ml.remote_artwork_id, t.disc_number, t.track_number, ml.remote_item_id,
                    NOT EXISTS (SELECT 1 FROM resource_link WHERE owner_type = 'track' AND owner_id = t.id AND role = 'artwork') AS is_missing
                  FROM media_location ml JOIN track t ON t.media_asset_id = ml.media_asset_id
                  WHERE ml.server_id = ? AND ml.remote_artwork_id IS NOT NULL AND ml.availability = 'available'
                )
                SELECT * FROM song WHERE is_missing OR album_id IN (SELECT album_id FROM song WHERE is_missing)
                ORDER BY album_id, disc_number, track_number, remote_item_id
                """, arguments: [server]) {
                let artwork: String = row["remote_artwork_id"], isKnown = LibraryText.canonicalAlbumTitle(row["album_title"]) != LibraryText.unknownAlbum
                let key = (isKnown ? row["album_id"] as String? : nil) ?? "\u{0}" + artwork
                if found[key] == nil {
                    order.append(key)
                    found[key] = ServerArtwork(id: artwork, trackIDs: [])
                }
                if row["is_missing"] { found[key]?.trackIDs.append(row["id"]) }
            }
            return order.compactMap { found[$0] }.filter { !$0.trackIDs.isEmpty }
        }
    }

    /// The server's songs without lyrics or a cover that were not looked up
    /// yet. Of a recording's versions only the one shown counts; what the
    /// user took away is not missing.
    public func incompleteServerSongs(_ server: String) throws -> [String] {
        try pool.read { db in
            try String.fetchAll(db, sql: """
                SELECT t.id FROM media_location ml JOIN track t ON t.media_asset_id = ml.media_asset_id
                WHERE ml.server_id = ? AND ml.kind = 'remote' AND ml.availability = 'available'
                  AND NOT EXISTS (SELECT 1 FROM recording_version v WHERE v.track_id = t.id AND v.is_lead = 0)
                  AND NOT EXISTS (SELECT 1 FROM background_job j WHERE j.kind = ? AND j.target_type = 'track' AND j.target_id = t.id)
                  AND (NOT EXISTS (SELECT 1 FROM resource_link WHERE owner_type = 'track' AND owner_id = t.id AND role = 'artwork')
                    OR NOT EXISTS (SELECT 1 FROM resource_link WHERE owner_type = 'track' AND owner_id = t.id AND role LIKE 'lyrics.%'))
                ORDER BY t.album_id, t.disc_number, t.track_number, t.id
                """, arguments: [server, JobKind.enrichTrack.rawValue])
        }
    }

    /// One cover for every song of `tracks` that still has none.
    public func fillServerArtwork(_ tracks: [String], hash: String, server: String) async throws {
        _ = try await perform { db, context in
            let source = ValueSource.network(provider: server, at: context.now)
            for id in try String.fetchAll(db, sql: """
                SELECT id FROM track t WHERE id IN (SELECT value FROM json_each(?))
                  AND NOT EXISTS (SELECT 1 FROM resource_link WHERE owner_type = 'track' AND owner_id = t.id AND role = 'artwork')
                """, arguments: [EffectiveMetadata.jsonArray(tracks)]) {
                try self.putArtwork(db, .track(id), hash: hash, source: source, context: &context)
            }
        }
    }

    /// Where servers have this song or another of its recording.
    public func serverItems(of track: String) throws -> [ServerItem] {
        try pool.read { db in try Self.serverItems(db, of: track) }
    }

    static func serverItems(_ db: Database, of track: String) throws -> [ServerItem] {
        let ids = try [track] + (otherVersions(db, of: [track])[track] ?? [])
        return try Row.fetchAll(db, sql: """
            SELECT ml.server_id, ml.remote_item_id, ml.remote_artwork_id FROM track t JOIN media_location ml ON ml.media_asset_id = t.media_asset_id
            WHERE t.id IN (SELECT value FROM json_each(?1)) AND ml.kind = 'remote' AND ml.availability = 'available' ORDER BY t.id != ?2, t.id
            """, arguments: [EffectiveMetadata.jsonArray(ids), track]).map {
                ServerItem(serverID: $0["server_id"], itemID: $0["remote_item_id"], artworkID: $0["remote_artwork_id"])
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
            INSERT INTO media_location (id, media_asset_id, kind, server_id, remote_item_id, remote_artwork_id, is_primary, availability)
            VALUES (?, ?, 'remote', ?, ?, ?, 1, 'available')
            """).execute(arguments: [UUID().uuidString, asset, server, song.id, song.artworkID])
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
        if hasNewAudio {
            try db.cachedStatement(sql: "UPDATE media_location SET measured_ms = NULL WHERE media_asset_id = ? AND measured_ms IS NOT NULL").execute(arguments: [asset])
        }
        let measured = try Int64.fetchOne(db.cachedStatement(sql: "SELECT measured_ms FROM media_location WHERE media_asset_id = ? AND kind = 'remote'"), arguments: [asset])
        try db.cachedStatement(sql: "UPDATE track SET duration_ms = ?1, updated_seq = ?2 WHERE id = ?3 AND duration_ms != ?1")
            .execute(arguments: [measured ?? song.milliseconds, context.seq, track])
        if hasNewAudio || db.changesCount > 0 { context.trackUpdated(track, [.display]) }
        try Self.setServerAvailability(db, "available", assets: [asset], context: &context)
        // Only what a later cover is asked for by; nothing shown changes.
        try db.cachedStatement(sql: "UPDATE media_location SET remote_artwork_id = ?1 WHERE media_asset_id = ?2 AND kind = 'remote' AND remote_artwork_id IS NOT ?1")
            .execute(arguments: [song.artworkID, asset])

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
            UPDATE track SET availability = ?1, updated_seq = ?2 WHERE availability != ?1 AND media_asset_id IN (SELECT value FROM json_each(?3))
              -- A downloaded song plays without its server.
              AND (?1 = 'available' OR NOT EXISTS (
                SELECT 1 FROM media_location ml JOIN server_download d ON d.server_id = ml.server_id AND d.remote_item_id = ml.remote_item_id
                WHERE ml.media_asset_id = track.media_asset_id AND d.file_name IS NOT NULL))
            RETURNING id
            """, arguments: [state, context.seq, list]) {
            context.trackUpdated(id, [.display])
            context.batch.media.insert(id)
        }
    }
}

/// A song that left its server's list, or one that came.
struct RenamedSong {
    static let durationToleranceMs: Int64 = 2_000

    var id: String
    var asset: String
    var item: String
    var milliseconds: Int64
    private var title: String
    /// Empty when the server does not know them.
    private var artists: Set<String>

    init?(_ row: Row) {
        guard let title: String = row["title"] else { return nil }
        self.init(id: row["id"], asset: row["media_asset_id"], item: row["remote_item_id"], milliseconds: row["duration_ms"], title: title, artist: row["artist"])
    }

    /// `nil`: there is nothing to tell it by.
    init?(id: String, asset: String, item: String, milliseconds: Int64, title: String, artist: String?) {
        self.title = Self.key(title)
        guard milliseconds > 0, !self.title.isEmpty else { return nil }
        self.id = id
        self.asset = asset
        self.item = item
        self.milliseconds = milliseconds
        artists = Set(LibraryText.artistComponents(artist).map { Self.key($0.canonicalName) }).subtracting(Self.unknownArtists)
    }

    private static let unknownArtists: Set<String> = ["", key(LibraryText.unknownArtist), "未知艺术家", "未知艺人", "unknownartist", "unknown"]

    /// Letters and digits only, whatever their case or width.
    private static func key(_ text: String) -> String {
        LibraryText.comparisonKey(text).unicodeScalars.reduce(into: "") { if CharacterSet.alphanumerics.contains($1) { $0.unicodeScalars.append($1) } }
    }

    /// The same name, or one that merely has the artist added to it.
    func isRenamed(_ other: RenamedSong) -> Bool {
        guard abs(milliseconds - other.milliseconds) <= Self.durationToleranceMs,
              artists.isEmpty || other.artists.isEmpty || !artists.isDisjoint(with: other.artists) else { return false }
        if title == other.title { return true }
        let (short, long) = title.count < other.title.count ? (title, other.title) : (other.title, title)
        return artists.union(other.artists).contains { long == short + $0 || long == $0 + short }
    }

    /// Only songs that have no second candidate, on either side.
    static func pairs(_ old: [RenamedSong], _ new: [RenamedSong]) -> [(RenamedSong, RenamedSong)] {
        // By length, as a list may be thousands long.
        let byLength = Dictionary(grouping: new.indices) { new[$0].milliseconds / durationToleranceMs }
        let matches = old.map { song in
            let slot = song.milliseconds / durationToleranceMs
            return (slot - 1 ... slot + 1).flatMap { byLength[$0] ?? [] }.filter { song.isRenamed(new[$0]) }
        }
        let claims = matches.joined().reduce(into: [Int: Int]()) { $0[$1, default: 0] += 1 }
        return zip(old, matches).compactMap { song, found in
            guard found.count == 1, let only = found.first, claims[only] == 1 else { return nil }
            return (song, new[only])
        }
    }
}
