import Foundation
import GRDB

/// A server's song the library keeps, or wants to keep, a file of.
public struct ServerDownload: Sendable, Equatable, Identifiable {
    public var trackID: String
    public var serverID: String
    public var itemID: String
    public var title: String
    public var artist: String
    /// The ending of its file on the server.
    public var format: String?
    /// The size the server lists, 0 when it does not say.
    public var bytes: Int64
    /// In `Downloads/`; nil until it has arrived.
    public var fileName: String?
    /// Why it did not arrive; asking for it again clears this.
    public var problem: String?
    /// The server lists another size than when the file arrived.
    public var isOutdated: Bool
    /// The server no longer has the song.
    public var isGone: Bool
    public var id: String { trackID }

    public var isWaiting: Bool { !isGone && problem == nil && (fileName == nil || isOutdated) }
}

public struct ServerDownloads: Sendable, Equatable {
    /// In the order they were asked for.
    public var songs: [ServerDownload] = []
    /// Playlists whose songs, later ones too, are downloaded.
    public var playlists: Set<String> = []

    public init() {}
}

extension LibraryStore {
    /// Where the files are. They come from servers and can be fetched again.
    public var downloadsURL: URL { rootURL.appendingPathComponent("Downloads", isDirectory: true) }

    public func serverDownloads() throws -> Snapshot<ServerDownloads> {
        try snapshot { db in
            var result = ServerDownloads()
            result.songs = try Row.fetchAll(db, sql: """
                SELECT d.*, t.id AS track_id, t.title, t.artist_display, a.format, a.byte_size, ml.availability
                FROM server_download d
                JOIN media_location ml ON ml.server_id = d.server_id AND ml.remote_item_id = d.remote_item_id
                JOIN media_asset a ON a.id = ml.media_asset_id JOIN track t ON t.media_asset_id = a.id
                WHERE d.is_wanted ORDER BY d.id
                """).map { row in
                    let file: String? = row["file_name"], bytes: Int64 = row["byte_size"], listed: Int64 = row["listed_bytes"]
                    return ServerDownload(
                        trackID: row["track_id"], serverID: row["server_id"], itemID: row["remote_item_id"], title: row["title"],
                        artist: row["artist_display"], format: row["format"], bytes: bytes, fileName: file, problem: row["problem"],
                        isOutdated: file != nil && bytes != listed, isGone: (row["availability"] as String) != "available")
                }
            result.playlists = Set(try String.fetchAll(db, sql: "SELECT playlist_id FROM server_download_playlist"))
            return result
        }
    }

    /// Those of `tracks` that a server has.
    public func serverSongs(among tracks: [String]) throws -> [String] {
        try pool.read { db in
            try String.fetchAll(db, sql: """
                SELECT t.id FROM json_each(?) j JOIN track t ON t.id = j.value JOIN media_location ml ON ml.media_asset_id = t.media_asset_id
                WHERE ml.kind = 'remote' AND ml.availability = 'available' ORDER BY j.key
                """, arguments: [EffectiveMetadata.jsonArray(tracks)])
        }
    }

    /// Every song of a server, by the server's name for it.
    public func serverSongItems() throws -> [(trackID: String, serverID: String, itemID: String)] {
        try pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT t.id, ml.server_id, ml.remote_item_id FROM media_location ml JOIN track t ON t.media_asset_id = ml.media_asset_id
                WHERE ml.kind = 'remote'
                """).map { row in (trackID: row["id"], serverID: row["server_id"], itemID: row["remote_item_id"]) }
        }
    }

    /// Asks for the files of these songs, and again for those that failed.
    public func requestDownloads(_ tracks: [String]) async throws {
        _ = try await perform { db, context in
            for server in try String.fetchAll(db, sql: """
                INSERT INTO server_download (server_id, remote_item_id, is_wanted)
                SELECT ml.server_id, ml.remote_item_id, 1 FROM json_each(?) j JOIN track t ON t.id = j.value
                JOIN media_location ml ON ml.media_asset_id = t.media_asset_id
                WHERE ml.kind = 'remote' AND ml.availability = 'available' ORDER BY j.key
                ON CONFLICT (server_id, remote_item_id) DO UPDATE SET is_wanted = 1, problem = NULL WHERE NOT is_wanted OR problem IS NOT NULL
                RETURNING server_id
                """, arguments: [EffectiveMetadata.jsonArray(tracks)]) { context.batch.sources.insert(server) }
        }
    }

    /// Lets go of the files of these songs. One a liked song or a playlist
    /// would bring back stays away until it is asked for by name.
    public func removeDownloads(_ tracks: [String]) async throws {
        _ = try await perform { db, context in try self.removeDownloads(db, tracks, context: &context) }
    }

    private func removeDownloads(_ db: Database, _ tracks: [String], context: inout CommandContext) throws {
        let list = EffectiveMetadata.jsonArray(tracks)
        for server in try String.fetchAll(db, sql: """
            UPDATE server_download SET is_wanted = 0, file_name = NULL, listed_bytes = 0, problem = NULL
            WHERE is_wanted AND (server_id, remote_item_id) IN (
              SELECT ml.server_id, ml.remote_item_id FROM track t JOIN media_location ml ON ml.media_asset_id = t.media_asset_id
              WHERE ml.kind = 'remote' AND t.id IN (SELECT value FROM json_each(?)))
            RETURNING server_id
            """, arguments: [list]) { context.batch.sources.insert(server) }
        // Without its file a song the server dropped cannot be played.
        for id in try String.fetchAll(db, sql: """
            UPDATE track SET availability = 'missing', updated_seq = ?1 WHERE availability = 'available' AND id IN (SELECT value FROM json_each(?2))
              AND EXISTS (SELECT 1 FROM media_location ml WHERE ml.media_asset_id = track.media_asset_id AND ml.kind = 'remote' AND ml.availability = 'missing')
            RETURNING id
            """, arguments: [context.seq, list]) {
            context.trackUpdated(id, [.display])
            context.batch.media.insert(id)
        }
    }

    /// Whether a playlist's songs are downloaded, now and when more join it.
    /// Turned off, the files go that no liked song or other playlist wants.
    public func setPlaylistDownloads(_ playlist: String, _ downloads: Bool, liked: Bool) async throws {
        _ = try await perform { db, context in
            guard try Bool.fetchOne(db, sql: "SELECT 1 FROM playlist WHERE id = ?", arguments: [playlist]) == true else {
                throw CommandError.notFound(playlist)
            }
            context.batch.playlists.insert(playlist)
            if downloads {
                try db.execute(sql: "INSERT OR IGNORE INTO server_download_playlist (playlist_id) VALUES (?)", arguments: [playlist])
                // Asked for by name: songs let go of before come back.
                try db.execute(sql: """
                    UPDATE server_download SET is_wanted = 1, problem = NULL WHERE (server_id, remote_item_id) IN (
                      SELECT ml.server_id, ml.remote_item_id FROM playlist_entry e JOIN track t ON t.id = e.track_id
                      JOIN media_location ml ON ml.media_asset_id = t.media_asset_id WHERE e.playlist_id = ? AND ml.kind = 'remote')
                    """, arguments: [playlist])
                return
            }
            try db.execute(sql: "DELETE FROM server_download_playlist WHERE playlist_id = ?", arguments: [playlist])
            let songs = try String.fetchAll(db, sql: """
                SELECT DISTINCT \(Self.leading("e.track_id")) FROM playlist_entry e WHERE e.playlist_id = ?1
                """, arguments: [playlist])
            let others = Set(try String.fetchAll(db, sql: Self.followedSongs, arguments: [liked]))
            try self.removeDownloads(db, songs.filter { !others.contains($0) }, context: &context)
        }
    }

    /// Asks for the songs that followed playlists and, with `liked`, likes
    /// have brought since. A recording with a file here needs none.
    public func followDownloads(liked: Bool) async throws {
        _ = try await perform { db, context in
            let songs = EffectiveMetadata.jsonArray(try String.fetchAll(db, sql: Self.followedSongs, arguments: [liked]))
            for server in try String.fetchAll(db, sql: """
                INSERT INTO server_download (server_id, remote_item_id, is_wanted)
                SELECT ml.server_id, ml.remote_item_id, 1 FROM json_each(?) j JOIN track t ON t.id = j.value
                JOIN media_location ml ON ml.media_asset_id = t.media_asset_id
                WHERE ml.kind = 'remote' AND ml.availability = 'available' ORDER BY j.key
                ON CONFLICT (server_id, remote_item_id) DO NOTHING RETURNING server_id
                """, arguments: [songs]) { context.batch.sources.insert(server) }
            // Nothing would bring these back any more, so nothing to remember.
            try db.execute(sql: """
                DELETE FROM server_download WHERE NOT is_wanted AND (server_id, remote_item_id) NOT IN (
                  SELECT ml.server_id, ml.remote_item_id FROM json_each(?) j JOIN track t ON t.id = j.value
                  JOIN media_location ml ON ml.media_asset_id = t.media_asset_id WHERE ml.kind = 'remote')
                """, arguments: [songs])
            if db.changesCount > 0 { context.keepsRecords = true }
        }
    }

    /// The song that stands for a recording in lists.
    private static func leading(_ track: String) -> String {
        """
        coalesce((SELECT lead.track_id FROM recording_version rv JOIN recording_version lead ON lead.recording_id = rv.recording_id AND lead.is_lead = 1
          WHERE rv.track_id = \(track)), \(track))
        """
    }

    /// `?1`: whether liked songs count.
    private static let followedSongs = """
        SELECT DISTINCT song FROM (
          SELECT \(leading("e.track_id")) AS song, 0 AS part, e.playlist_id AS list, e.position AS place FROM playlist_entry e
          WHERE e.playlist_id IN (SELECT playlist_id FROM server_download_playlist)
          UNION ALL
          SELECT s.track_id, 1, '', 0 FROM track_stats s WHERE ?1 AND s.like_state = 'liked' AND s.track_id NOT IN (\(mergedTracks))
          ORDER BY part, list, place)
        """

    /// A song's file is in place. `listedBytes`: the size the server listed
    /// when it was fetched. False: nobody wants it any more.
    public func downloadArrived(_ item: String, server: String, fileName: String, listedBytes: Int64) async throws -> Bool {
        try await perform { db, context in
            try db.execute(sql: """
                UPDATE server_download SET file_name = ?, listed_bytes = ?, problem = NULL WHERE server_id = ? AND remote_item_id = ? AND is_wanted
                """, arguments: [fileName, listedBytes, server, item])
            guard db.changesCount > 0 else { return }
            context.batch.sources.insert(server)
            for id in try String.fetchAll(db, sql: """
                UPDATE track SET availability = 'available', updated_seq = ? WHERE availability != 'available' AND media_asset_id IN (
                  SELECT media_asset_id FROM media_location WHERE server_id = ? AND remote_item_id = ?) RETURNING id
                """, arguments: [context.seq, server, item]) {
                context.trackUpdated(id, [.display])
                context.batch.media.insert(id)
            }
        } != nil
    }

    public func downloadFailed(_ item: String, server: String, problem: String) async throws {
        _ = try await perform { db, context in
            try db.execute(sql: "UPDATE server_download SET problem = ? WHERE server_id = ? AND remote_item_id = ?", arguments: [problem, server, item])
            if db.changesCount > 0 { context.batch.sources.insert(server) }
        }
    }

    /// Files that are gone from `Downloads/` are fetched again.
    public func downloadsLost(_ fileNames: [String]) async throws {
        guard !fileNames.isEmpty else { return }
        _ = try await perform { db, context in
            for server in try String.fetchAll(db, sql: """
                UPDATE server_download SET file_name = NULL, listed_bytes = 0 WHERE file_name IN (SELECT value FROM json_each(?)) RETURNING server_id
                """, arguments: [EffectiveMetadata.jsonArray(fileNames)]) { context.batch.sources.insert(server) }
            for id in try String.fetchAll(db, sql: """
                UPDATE track SET availability = 'missing', updated_seq = ? WHERE availability = 'available' AND media_asset_id IN (
                  SELECT ml.media_asset_id FROM media_location ml JOIN server_download d ON d.server_id = ml.server_id AND d.remote_item_id = ml.remote_item_id
                  WHERE ml.availability = 'missing' AND d.file_name IS NULL) RETURNING id
                """, arguments: [context.seq]) {
                context.trackUpdated(id, [.display])
                context.batch.media.insert(id)
            }
        }
    }

    // MARK: Songs a server no longer has

    /// Takes songs their server dropped out of the library, all of them or
    /// those among `tracks`. One that returns there comes in again.
    public func removeGoneServerSongs(_ server: String, among tracks: [String]? = nil) async throws {
        _ = try await perform(durable: true) { db, context in
            let gone = try Self.goneSongs(db, server: server), chosen = tracks.map(Set.init)
            try self.removeTracks(db, gone.filter { chosen?.contains($0) != false }, ignoring: false, context: &context)
        }
    }

    static func goneSongs(_ db: Database, server: String) throws -> [String] {
        try String.fetchAll(db, sql: """
            SELECT t.id FROM media_location ml JOIN track t ON t.media_asset_id = ml.media_asset_id WHERE ml.server_id = ? AND ml.availability = 'missing'
            """, arguments: [server])
    }
}
