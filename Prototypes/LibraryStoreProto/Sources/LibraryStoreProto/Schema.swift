import GRDB

/// Subset of design.md §3 needed by the streaming-import prototype.
/// Table and column names follow the design so later prototypes extend this
/// file instead of replacing it.
enum Schema {
    static let applicationID: Int32 = 0x4D55_4349 // "MUCI"

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.execute(sql: """
            CREATE TABLE library (
              id TEXT PRIMARY KEY,
              instance_id TEXT NOT NULL,
              display_name TEXT NOT NULL,
              mode TEXT NOT NULL CHECK (mode IN ('managed','referenced')),
              change_seq INTEGER NOT NULL DEFAULT 0,
              tombstone_floor_seq INTEGER NOT NULL DEFAULT 0,
              generation TEXT NOT NULL
            ) STRICT;

            CREATE TABLE media_asset (
              id TEXT PRIMARY KEY,
              kind TEXT NOT NULL CHECK (kind IN ('file','program')),
              original_file_name TEXT NOT NULL,
              format TEXT,
              byte_size INTEGER NOT NULL,
              content_digest TEXT
            ) STRICT;

            CREATE TABLE media_location (
              id TEXT PRIMARY KEY,
              media_asset_id TEXT NOT NULL REFERENCES media_asset(id) ON DELETE CASCADE,
              kind TEXT NOT NULL CHECK (kind IN ('managed','referenced')),
              source_id TEXT,
              relative_path TEXT,
              is_primary INTEGER NOT NULL,
              availability TEXT NOT NULL,
              volume_uuid TEXT,
              file_id INTEGER,
              size INTEGER NOT NULL,
              mtime_ns INTEGER NOT NULL
            ) STRICT;
            CREATE UNIQUE INDEX media_location_primary ON media_location(media_asset_id) WHERE is_primary = 1;
            CREATE UNIQUE INDEX media_location_path ON media_location(source_id, relative_path);
            CREATE INDEX media_location_identity ON media_location(volume_uuid, file_id);

            CREATE TABLE track (
              id TEXT PRIMARY KEY,
              media_asset_id TEXT NOT NULL REFERENCES media_asset(id) ON DELETE RESTRICT,
              title TEXT NOT NULL,
              artist_display TEXT NOT NULL,
              album_title TEXT NOT NULL,
              title_sort TEXT NOT NULL,
              track_number INTEGER,
              year INTEGER,
              genre TEXT,
              duration_ms INTEGER NOT NULL,
              availability TEXT NOT NULL,
              has_artwork INTEGER NOT NULL,
              has_lyrics INTEGER NOT NULL,
              added_at INTEGER NOT NULL,
              updated_seq INTEGER NOT NULL,
              search_seq INTEGER NOT NULL
            ) STRICT;
            CREATE INDEX track_media ON track(media_asset_id);
            CREATE INDEX track_added ON track(added_at);
            CREATE INDEX track_title_sort ON track(title_sort);
            CREATE INDEX track_search_seq ON track(search_seq);

            CREATE TABLE metadata_value (
              entity_type TEXT NOT NULL CHECK (entity_type IN ('track','artist','album')),
              entity_id TEXT NOT NULL,
              field TEXT NOT NULL,
              selected_by TEXT NOT NULL CHECK (selected_by IN ('user','auto')),
              origin TEXT NOT NULL,
              provider TEXT NOT NULL DEFAULT '',
              value ANY,
              confidence REAL,
              recorded_at INTEGER,
              raw_source TEXT,
              PRIMARY KEY (entity_type, entity_id, field, selected_by, origin, provider)
            ) STRICT, WITHOUT ROWID;
            CREATE UNIQUE INDEX metadata_value_user ON metadata_value(entity_type, entity_id, field) WHERE selected_by = 'user';

            CREATE TABLE resource (
              hash TEXT PRIMARY KEY,
              kind TEXT NOT NULL CHECK (kind IN ('image','lyrics')),
              storage TEXT NOT NULL CHECK (storage IN ('file','inline')),
              ext TEXT NOT NULL,
              byte_size INTEGER NOT NULL
            ) STRICT;
            CREATE TABLE resource_data (
              hash TEXT PRIMARY KEY REFERENCES resource(hash) ON DELETE CASCADE,
              data BLOB NOT NULL
            ) STRICT;
            CREATE TABLE resource_link (
              owner_type TEXT NOT NULL,
              owner_id TEXT NOT NULL,
              role TEXT NOT NULL,
              resource_hash TEXT REFERENCES resource(hash) ON DELETE RESTRICT,
              origin TEXT NOT NULL,
              selected_by TEXT NOT NULL CHECK (selected_by IN ('user','auto')),
              provider TEXT NOT NULL DEFAULT '',
              recorded_at INTEGER,
              PRIMARY KEY (owner_type, owner_id, role),
              CHECK (resource_hash IS NOT NULL OR selected_by = 'user')
            ) STRICT, WITHOUT ROWID;
            CREATE INDEX resource_link_hash ON resource_link(resource_hash);

            CREATE TABLE background_job (
              id TEXT PRIMARY KEY,
              kind TEXT NOT NULL,
              state TEXT NOT NULL,
              result TEXT,
              created_at INTEGER NOT NULL
            ) STRICT;
            CREATE TABLE background_job_item (
              job_id TEXT NOT NULL REFERENCES background_job(id) ON DELETE CASCADE,
              seq INTEGER NOT NULL,
              input TEXT NOT NULL,
              state TEXT NOT NULL CHECK (state IN ('succeeded','failed','skipped')),
              track_id TEXT,
              error TEXT,
              PRIMARY KEY (job_id, seq)
            ) STRICT, WITHOUT ROWID;
            """)
        }
        return migrator
    }
}
