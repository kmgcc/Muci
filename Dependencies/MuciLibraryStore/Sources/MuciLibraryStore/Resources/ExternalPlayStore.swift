import Foundation
import GRDB

/// One time a song was heard in another player, named as that player names it.
public struct ExternalPlay: Sendable, Equatable {
    /// A library's song the player's was matched with.
    public struct Match: Sendable, Equatable {
        public var libraryID: String
        public var trackID: String

        public init(libraryID: String, trackID: String) {
            self.libraryID = libraryID
            self.trackID = trackID
        }
    }

    /// The player's bundle ID.
    public var player: String
    /// The same for every play of the song in this player.
    public var songKey: String
    public var title: String
    public var artist: String?
    public var album: String?
    public var durationMs: Int64?
    /// What else the player says of the song, as JSON.
    public var attributes: String?
    public var match: Match?
    public var playedAt: Int64
    public var endedAt: Int64?
    public var playedMs: Int64?
    public var endPositionMs: Int64?
    /// The listener's time zone, for the local day of the play.
    public var utcOffsetSeconds: Int?
    /// Makes a retried write a no-op.
    public var eventUUID = UUID().uuidString

    public init(player: String, songKey: String, title: String, playedAt: Int64) {
        self.player = player
        self.songKey = songKey
        self.title = title
        self.playedAt = playedAt
    }
}

/// What was heard in other players, in a database of its own: it belongs to
/// no library, and clearing caches leaves it alone.
public actor ExternalPlayStore {
    public static let fileName = "ExternalPlays.sqlite"
    /// Of a released version, only ever raised together with an upgrade step.
    private static let version = 1

    private let url: URL
    private var database: DatabaseQueue?

    /// The file is made with the first play.
    public init(directory: URL) {
        url = directory.appendingPathComponent(Self.fileName)
    }

    public func record(_ play: ExternalPlay) throws {
        try open().write { db in
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM play WHERE event_uuid = ?)", arguments: [play.eventUUID]) == false else { return }
            // The song is as the player last described it.
            try db.execute(sql: """
                INSERT INTO song (player, song_key, title, artist, album, duration_ms, attributes) VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (player, song_key) DO UPDATE SET title = excluded.title, artist = coalesce(excluded.artist, artist),
                  album = coalesce(excluded.album, album), duration_ms = coalesce(excluded.duration_ms, duration_ms),
                  attributes = coalesce(excluded.attributes, attributes)
                """, arguments: [play.player, play.songKey, play.title, play.artist, play.album, play.durationMs, play.attributes])
            try db.execute(sql: """
                INSERT INTO play (song_id, library_id, track_id, played_at, ended_at, played_ms, end_position_ms, utc_offset_s, event_uuid)
                SELECT id, ?, ?, ?, ?, ?, ?, ?, ? FROM song WHERE player = ? AND song_key = ?
                """, arguments: [play.match?.libraryID, play.match?.trackID, play.playedAt, play.endedAt, play.playedMs, play.endPositionMs,
                                 play.utcOffsetSeconds, play.eventUUID, play.player, play.songKey])
        }
    }

    /// Newest first.
    public func plays(limit: Int = 200) throws -> [ExternalPlay] {
        try open().read { db in
            try Row.fetchAll(db, sql: """
                SELECT p.*, s.player, s.song_key, s.title, s.artist, s.album, s.duration_ms, s.attributes
                FROM play p JOIN song s ON s.id = p.song_id ORDER BY p.played_at DESC, p.id DESC LIMIT ?
                """, arguments: [limit]).map { row in
                var play = ExternalPlay(player: row["player"], songKey: row["song_key"], title: row["title"], playedAt: row["played_at"])
                (play.artist, play.album, play.durationMs, play.attributes) = (row["artist"], row["album"], row["duration_ms"], row["attributes"])
                if let library: String = row["library_id"], let track: String = row["track_id"] {
                    play.match = ExternalPlay.Match(libraryID: library, trackID: track)
                }
                (play.endedAt, play.playedMs, play.endPositionMs) = (row["ended_at"], row["played_ms"], row["end_position_ms"])
                play.utcOffsetSeconds = row["utc_offset_s"]
                play.eventUUID = row["event_uuid"]
                return play
            }
        }
    }

    private func open() throws -> DatabaseQueue {
        if let database { return database }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var config = Configuration()
        config.foreignKeysEnabled = true
        config.busyMode = .timeout(5)
        let queue = try DatabaseQueue(path: url.path, configuration: config)
        try queue.write { db in
            switch try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0 {
            case Self.version: break
            case 0:
                try Self.create(db)
                try db.execute(sql: "PRAGMA user_version = \(Self.version)")
            default: throw CommandError.invalid("external plays were written by a newer version")
            }
        }
        database = queue
        return queue
    }

    private static func create(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE song (
              id INTEGER PRIMARY KEY,
              -- The player's bundle ID, and how it tells the song from others:
              -- by its own ID, else by name, artist and length.
              player TEXT NOT NULL,
              song_key TEXT NOT NULL,
              title TEXT NOT NULL, artist TEXT, album TEXT, duration_ms INTEGER,
              -- What else the player says of it, as JSON.
              attributes TEXT,
              UNIQUE (player, song_key)
            ) STRICT;
            CREATE TABLE play (
              id INTEGER PRIMARY KEY,
              song_id INTEGER NOT NULL REFERENCES song(id) ON DELETE CASCADE,
              -- The song of the library open at the time that it was matched
              -- with. Either may be gone by now.
              library_id TEXT, track_id TEXT,
              played_at INTEGER NOT NULL,
              ended_at INTEGER, played_ms INTEGER, end_position_ms INTEGER, utc_offset_s INTEGER,
              event_uuid TEXT NOT NULL UNIQUE
            ) STRICT;
            CREATE INDEX play_song ON play(song_id);
            CREATE INDEX play_played ON play(played_at);
            CREATE INDEX play_track ON play(track_id) WHERE track_id IS NOT NULL;
            """)
    }
}
