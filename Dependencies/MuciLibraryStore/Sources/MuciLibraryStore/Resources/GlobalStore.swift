import Foundation
import GRDB

/// Global resource store (design §2.3, D8): user choices for external
/// playback and out-of-library albums. Not bound to any library; automatic
/// match results live in a clearable cache elsewhere and never here.
public final class GlobalStore: Sendable {
    public let rootURL: URL
    let pool: DatabasePool
    let artwork: HashFileArea
    let motion: HashFileArea

    public init(rootURL: URL) throws {
        self.rootURL = rootURL
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        var config = Configuration()
        config.foreignKeysEnabled = true
        config.busyMode = .timeout(5)
        pool = try DatabasePool(path: rootURL.appendingPathComponent("Global.sqlite").path, configuration: config)
        try Self.migrator.migrate(pool)
        let staging = rootURL.appendingPathComponent("Staging")
        artwork = HashFileArea(root: rootURL.appendingPathComponent("Artwork"), staging: staging)
        motion = HashFileArea(root: rootURL.appendingPathComponent("Motion"), staging: staging)
    }

    private static let provenance = """
      origin TEXT NOT NULL CHECK (origin IN ('user','user_file','embedded','local_file','network','inferred','generated','unknown')),
      selected_by TEXT NOT NULL CHECK (selected_by IN ('user','auto')),
      provider TEXT NOT NULL DEFAULT '',
      provider_item_id TEXT,
      source_url TEXT,
      confidence REAL,
      match_kind TEXT,
      recorded_at INTEGER,
      raw_source TEXT
    """

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.execute(sql: """
                CREATE TABLE external_item (
                  key TEXT PRIMARY KEY,
                  title TEXT, artist TEXT, album TEXT,
                  duration_ms INTEGER,
                  last_seen_at INTEGER
                ) STRICT;
                CREATE TABLE resource (
                  hash TEXT PRIMARY KEY,
                  kind TEXT NOT NULL CHECK (kind IN ('image','lyrics')),
                  storage TEXT NOT NULL CHECK (storage IN ('file','inline')),
                  ext TEXT, mime TEXT,
                  byte_size INTEGER NOT NULL,
                  original_file_name TEXT,
                  width INTEGER, height INTEGER
                ) STRICT;
                CREATE TABLE resource_data (
                  hash TEXT PRIMARY KEY REFERENCES resource(hash) ON DELETE CASCADE,
                  data BLOB NOT NULL
                ) STRICT;
                CREATE TABLE motion_artwork (
                  hash TEXT PRIMARY KEY,
                  ext TEXT NOT NULL,
                  byte_size INTEGER NOT NULL,
                  width INTEGER, height INTEGER, duration_ms INTEGER,
                  created_at INTEGER
                ) STRICT;
                -- Only user rows: the store holds user data, never match results.
                CREATE TABLE external_value (
                  key TEXT NOT NULL REFERENCES external_item(key) ON DELETE CASCADE,
                  field TEXT NOT NULL,
                  value ANY,
                  \(provenance),
                  PRIMARY KEY (key, field),
                  CHECK (selected_by = 'user')
                ) STRICT, WITHOUT ROWID;
                CREATE TABLE external_resource_link (
                  owner_key TEXT NOT NULL REFERENCES external_item(key) ON DELETE CASCADE,
                  role TEXT NOT NULL,
                  resource_hash TEXT REFERENCES resource(hash) ON DELETE RESTRICT,
                  format TEXT,
                  \(provenance),
                  PRIMARY KEY (owner_key, role),
                  CHECK (selected_by = 'user')
                ) STRICT, WITHOUT ROWID;
                -- owner_key: an external item key, or an album identity
                -- (`named:<album>\\0<artist>` / `apple:<catalog id>`).
                CREATE TABLE external_motion_link (
                  owner_key TEXT NOT NULL,
                  variant TEXT NOT NULL,
                  motion_hash TEXT REFERENCES motion_artwork(hash) ON DELETE RESTRICT,
                  loop_start_ms INTEGER, loop_duration_ms INTEGER,
                  \(provenance),
                  PRIMARY KEY (owner_key, variant),
                  CHECK (selected_by = 'user')
                ) STRICT, WITHOUT ROWID;
                """)
        }
        // File GC candidates: content no choice points at any more, deleted
        // after a 24-hour grace period (same rule as a library's areas, §7).
        migrator.registerMigration("v2") { db in
            try db.execute(sql: """
                CREATE TABLE file_gc (
                  area TEXT NOT NULL CHECK (area IN ('Artwork','Motion')),
                  hash TEXT NOT NULL,
                  ext TEXT NOT NULL,
                  byte_size INTEGER NOT NULL,
                  state TEXT NOT NULL DEFAULT 'waiting' CHECK (state IN ('waiting','deleting','quarantined')),
                  not_before INTEGER NOT NULL,
                  last_error TEXT,
                  PRIMARY KEY (area, hash)
                ) STRICT, WITHOUT ROWID;
                """)
        }
        return migrator
    }
}
