import Foundation
import GRDB

/// Brings a library database of an earlier version to the current one. A step
/// says what one version changed and stays as it is when the schema moves on;
/// `Schema.create` is what all steps together arrive at.
enum SchemaUpgrade {
    /// The version each step starts from.
    private static let steps: [Int32: @Sendable (Database) throws -> Void] = [1: serversAndRepeatedEntries]

    /// All steps in one transaction: a database is either as it was or
    /// current. The caller has made a backup if the file matters.
    static func run(_ writer: some DatabaseWriter) throws {
        try writer.barrierWriteWithoutTransaction { db in
            // Tables are rebuilt, which needs the references to rest. Has no
            // effect inside a transaction.
            try db.execute(sql: "PRAGMA foreign_keys = OFF; PRAGMA synchronous = FULL; PRAGMA fullfsync = ON")
            defer { try? db.execute(sql: "PRAGMA foreign_keys = ON; PRAGMA synchronous = NORMAL; PRAGMA fullfsync = OFF") }
            try db.inTransaction(.immediate) {
                var version = try Schema.version(db)
                while version < Schema.currentVersion {
                    guard let step = steps[version] else { throw LibraryStoreError.notAMuciLibrary }
                    try step(db)
                    version += 1
                }
                guard try Row.fetchOne(db, sql: "PRAGMA foreign_key_check") == nil else { throw LibraryStoreError.damaged }
                try db.execute(sql: "PRAGMA user_version = \(version)")
                return .commit
            }
        }
    }

    /// 1 (Muci 2.6.0) → 2: music servers, songs that are on one,
    /// libraries without local songs, songs that are one recording, playlists
    /// that hold a song more than once, where a play was heard from, when a song
    /// was liked and a playlist changed, and what other devices know.
    private static func serversAndRepeatedEntries(_ db: Database) throws {
        try db.execute(sql: """
        -- Music servers, each with one account. The password is in the keychain.
        CREATE TABLE server (
          id TEXT PRIMARY KEY,
          plugin_id TEXT NOT NULL,
          display_name TEXT NOT NULL,
          account TEXT NOT NULL,
          created_at INTEGER,
          -- When its list of songs was last read to the end.
          indexed_at INTEGER
        ) STRICT;
        -- Songs the user took out of the library: they stay out.
        CREATE TABLE server_removed_item (
          server_id TEXT NOT NULL REFERENCES server(id) ON DELETE CASCADE,
          remote_item_id TEXT NOT NULL,
          removed_at INTEGER NOT NULL,
          PRIMARY KEY (server_id, remote_item_id)
        ) STRICT, WITHOUT ROWID;
        -- The addresses of one server over different networks, the preferred one first.
        CREATE TABLE server_route (
          server_id TEXT NOT NULL REFERENCES server(id) ON DELETE CASCADE,
          position INTEGER NOT NULL,
          url TEXT NOT NULL,
          PRIMARY KEY (server_id, position)
        ) STRICT, WITHOUT ROWID;
        -- Songs heard here that their server has not been told of.
        CREATE TABLE server_play (
          id INTEGER PRIMARY KEY,
          server_id TEXT NOT NULL REFERENCES server(id) ON DELETE CASCADE,
          remote_item_id TEXT NOT NULL,
          played_at INTEGER NOT NULL,
          -- Sent before, and no answer came.
          was_sent INTEGER NOT NULL
        ) STRICT;
        CREATE INDEX server_play_time ON server_play(server_id, played_at);
        -- What the server last said of a song, and what the user wants instead.
        CREATE TABLE server_like (
          server_id TEXT NOT NULL REFERENCES server(id) ON DELETE CASCADE,
          remote_item_id TEXT NOT NULL,
          liked INTEGER,
          wanted INTEGER,
          PRIMARY KEY (server_id, remote_item_id)
        ) STRICT, WITHOUT ROWID;
        -- Playlists that belong to a server: name, comment and songs as both
        -- sides last agreed on them.
        CREATE TABLE server_playlist (
          playlist_id TEXT PRIMARY KEY REFERENCES playlist(id) ON DELETE CASCADE,
          server_id TEXT NOT NULL REFERENCES server(id) ON DELETE CASCADE,
          -- NULL until the server has it.
          remote_playlist_id TEXT,
          is_editable INTEGER NOT NULL,
          revision TEXT,
          name TEXT NOT NULL,
          comment TEXT NOT NULL DEFAULT '',
          -- JSON lists of the server's song IDs; `shown`: those the library has.
          items TEXT NOT NULL DEFAULT '[]',
          shown TEXT NOT NULL DEFAULT '[]',
          -- Changes of its songs the server does not have.
          edits INTEGER NOT NULL DEFAULT 0
        ) STRICT, WITHOUT ROWID;
        CREATE UNIQUE INDEX server_playlist_remote ON server_playlist(server_id, remote_playlist_id);
        -- Deleted here, and still on the server.
        CREATE TABLE server_deleted_playlist (
          server_id TEXT NOT NULL REFERENCES server(id) ON DELETE CASCADE,
          remote_playlist_id TEXT NOT NULL,
          PRIMARY KEY (server_id, remote_playlist_id)
        ) STRICT, WITHOUT ROWID;
        -- Songs of servers kept as files in `Downloads/`, in the order asked for.
        CREATE TABLE server_download (
          id INTEGER PRIMARY KEY,
          server_id TEXT NOT NULL REFERENCES server(id) ON DELETE CASCADE,
          remote_item_id TEXT NOT NULL,
          -- 0: the user let go of it, though a like or a playlist asks for it.
          is_wanted INTEGER NOT NULL,
          -- NULL until it has arrived.
          file_name TEXT,
          -- The size the server listed for that file.
          listed_bytes INTEGER NOT NULL DEFAULT 0,
          problem TEXT,
          UNIQUE (server_id, remote_item_id)
        ) STRICT;
        -- Playlists whose songs are downloaded, later ones too.
        CREATE TABLE server_download_playlist (
          playlist_id TEXT PRIMARY KEY REFERENCES playlist(id) ON DELETE CASCADE
        ) STRICT, WITHOUT ROWID;

        CREATE TABLE media_location_new (
          id TEXT PRIMARY KEY,
          media_asset_id TEXT NOT NULL REFERENCES media_asset(id) ON DELETE CASCADE,
          kind TEXT NOT NULL CHECK (kind IN ('managed','referenced','remote')),
          managed_path TEXT,
          source_id TEXT REFERENCES source(id) ON DELETE SET NULL,
          relative_path TEXT,
          file_bookmark BLOB,
          last_known_path TEXT,
          -- A song of a server, by the server's own ID.
          server_id TEXT REFERENCES server(id) ON DELETE RESTRICT,
          remote_item_id TEXT,
          remote_artwork_id TEXT,
          -- How long the song really is, when the server lists it wrong.
          measured_ms INTEGER,
          is_primary INTEGER NOT NULL,
          availability TEXT NOT NULL,
          availability_checked_at INTEGER,
          volume_uuid TEXT,
          file_id INTEGER,
          size INTEGER NOT NULL DEFAULT 0,
          mtime_ns INTEGER NOT NULL DEFAULT 0,
          partial_digest TEXT,
          content_digest TEXT,
          video_source TEXT,
          CHECK ((kind = 'remote') = (server_id IS NOT NULL) AND (kind = 'remote') = (remote_item_id IS NOT NULL))
        ) STRICT;
        INSERT INTO media_location_new (id, media_asset_id, kind, managed_path, source_id, relative_path, file_bookmark, last_known_path,
          is_primary, availability, availability_checked_at, volume_uuid, file_id, size, mtime_ns, partial_digest, content_digest, video_source)
        SELECT id, media_asset_id, kind, managed_path, source_id, relative_path, file_bookmark, last_known_path,
          is_primary, availability, availability_checked_at, volume_uuid, file_id, size, mtime_ns, partial_digest, content_digest, video_source
        FROM media_location;
        DROP TABLE media_location;
        ALTER TABLE media_location_new RENAME TO media_location;
        CREATE UNIQUE INDEX media_location_primary ON media_location(media_asset_id) WHERE is_primary = 1;
        CREATE UNIQUE INDEX media_location_path ON media_location(source_id, relative_path) WHERE source_id IS NOT NULL;
        CREATE UNIQUE INDEX media_location_managed ON media_location(managed_path) WHERE managed_path IS NOT NULL;
        CREATE UNIQUE INDEX media_location_remote ON media_location(server_id, remote_item_id) WHERE server_id IS NOT NULL;
        CREATE INDEX media_location_identity ON media_location(volume_uuid, file_id);
        CREATE INDEX media_location_asset ON media_location(media_asset_id);
        -- Songs that are one recording; lists show the one that leads.
        CREATE TABLE recording_version (
          track_id TEXT PRIMARY KEY REFERENCES track(id) ON DELETE CASCADE,
          recording_id TEXT NOT NULL,
          is_lead INTEGER NOT NULL,
          -- `RecordingEvidence`; more kinds may come.
          evidence TEXT NOT NULL,
          linked_at INTEGER
        ) STRICT;
        CREATE INDEX recording_version_recording ON recording_version(recording_id);
        CREATE INDEX recording_version_merged ON recording_version(track_id) WHERE is_lead = 0;
        -- Songs the user took apart, the smaller ID first.
        CREATE TABLE recording_separation (
          track_id TEXT NOT NULL REFERENCES track(id) ON DELETE CASCADE,
          other_id TEXT NOT NULL REFERENCES track(id) ON DELETE CASCADE,
          PRIMARY KEY (track_id, other_id)
        ) STRICT, WITHOUT ROWID;
        CREATE INDEX recording_separation_other ON recording_separation(other_id);
        -- One song alone is no recording of several, and one always leads.
        CREATE TRIGGER recording_version_delete_cleanup AFTER DELETE ON recording_version BEGIN
          DELETE FROM recording_version WHERE recording_id = OLD.recording_id
            AND (SELECT count(*) FROM recording_version WHERE recording_id = OLD.recording_id) = 1;
          UPDATE recording_version SET is_lead = 1 WHERE track_id = (
            SELECT track_id FROM recording_version WHERE recording_id = OLD.recording_id ORDER BY is_lead DESC, linked_at, track_id LIMIT 1);
        END;
        CREATE TABLE library_new (
          id TEXT PRIMARY KEY,
          instance_id TEXT NOT NULL,
          display_name TEXT NOT NULL,
          -- 'undecided' until the library takes its first local song.
          mode TEXT NOT NULL CHECK (mode IN ('managed','referenced','undecided')),
          change_seq INTEGER NOT NULL DEFAULT 0,
          tombstone_floor_seq INTEGER NOT NULL DEFAULT 0,
          generation TEXT NOT NULL,
          db_file_identity BLOB,
          migrated_from TEXT,
          created_at INTEGER
        ) STRICT;
        INSERT INTO library_new (id, instance_id, display_name, mode, change_seq, tombstone_floor_seq, generation, db_file_identity, migrated_from, created_at)
        SELECT id, instance_id, display_name, mode, change_seq, tombstone_floor_seq, generation, db_file_identity, migrated_from, created_at FROM library;
        DROP TABLE library;
        ALTER TABLE library_new RENAME TO library;
        CREATE TRIGGER media_location_mode_insert BEFORE INSERT ON media_location
        WHEN NEW.kind != 'remote' AND NEW.kind != (SELECT mode FROM library)
        BEGIN SELECT RAISE(ABORT, 'location kind does not match library mode'); END;

        CREATE TABLE playlist_entry_source_new (
          playlist_id TEXT NOT NULL REFERENCES playlist(id) ON DELETE CASCADE,
          track_id TEXT NOT NULL REFERENCES track(id) ON DELETE CASCADE,
          binding_id TEXT NOT NULL REFERENCES playlist_source_binding(id) ON DELETE CASCADE,
          PRIMARY KEY (playlist_id, track_id, binding_id)
        ) STRICT, WITHOUT ROWID;
        INSERT INTO playlist_entry_source_new SELECT playlist_id, track_id, binding_id FROM playlist_entry_source;
        DROP TABLE playlist_entry_source;
        ALTER TABLE playlist_entry_source_new RENAME TO playlist_entry_source;
        CREATE INDEX playlist_entry_source_binding ON playlist_entry_source(binding_id);
        CREATE INDEX playlist_entry_source_track ON playlist_entry_source(track_id);
        CREATE TABLE playlist_entry_new (
          id INTEGER PRIMARY KEY,
          playlist_id TEXT NOT NULL REFERENCES playlist(id) ON DELETE CASCADE,
          track_id TEXT NOT NULL REFERENCES track(id) ON DELETE CASCADE,
          position INTEGER NOT NULL,
          added_at INTEGER,
          manual INTEGER NOT NULL
        ) STRICT;
        INSERT INTO playlist_entry_new (playlist_id, track_id, position, added_at, manual)
        SELECT playlist_id, track_id, position, added_at, manual FROM playlist_entry ORDER BY playlist_id, position;
        DROP TABLE playlist_entry;
        ALTER TABLE playlist_entry_new RENAME TO playlist_entry;
        CREATE INDEX playlist_entry_member ON playlist_entry(playlist_id, track_id);
        CREATE INDEX playlist_entry_position ON playlist_entry(playlist_id, position);
        CREATE INDEX playlist_entry_track ON playlist_entry(track_id);
        CREATE TRIGGER playlist_entry_delete_cleanup AFTER DELETE ON playlist_entry
        WHEN NOT EXISTS (SELECT 1 FROM playlist_entry WHERE playlist_id = OLD.playlist_id AND track_id = OLD.track_id) BEGIN
          DELETE FROM playlist_entry_source WHERE playlist_id = OLD.playlist_id AND track_id = OLD.track_id;
        END;

        ALTER TABLE track_stats ADD COLUMN like_changed_at INTEGER;
        ALTER TABLE playlist ADD COLUMN updated_at INTEGER;
        ALTER TABLE playback_event ADD COLUMN server_id TEXT;
        ALTER TABLE playback_event ADD COLUMN remote_item_id TEXT;
        -- Deleting a row looks for what refers to it.
        CREATE INDEX media_companion_source ON media_companion(source_id);
        CREATE INDEX album_track_number_track ON album_track_number(track_id);
        CREATE INDEX playlist_source_binding_playlist ON playlist_source_binding(playlist_id);
        CREATE INDEX playlist_source_binding_source ON playlist_source_binding(source_id);
        CREATE INDEX binding_exclusion_track ON binding_exclusion(track_id);
        CREATE INDEX playlist_exclusion_track ON playlist_exclusion(track_id);
        CREATE INDEX conversion_record_track ON conversion_record(track_id);
        CREATE INDEX conversion_record_output ON conversion_record(output_media_asset_id);
        CREATE INDEX motion_alignment_motion ON motion_alignment(motion_hash);

        -- Keeps a server's songs in step between devices: what is known of
        -- them that the server itself cannot store.
        CREATE TABLE device_sync (
          id TEXT PRIMARY KEY,
          kind TEXT NOT NULL,
          server_id TEXT NOT NULL REFERENCES server(id) ON DELETE CASCADE,
          url TEXT NOT NULL,
          device_id TEXT NOT NULL,
          -- The service's history; another one after it was restored.
          epoch TEXT NOT NULL,
          -- Changes up to here were read.
          position INTEGER NOT NULL DEFAULT 0,
          -- The kinds of data known when everything was last read.
          format INTEGER NOT NULL,
          -- When everything here was last compared.
          compared_at INTEGER,
          synced_at INTEGER,
          UNIQUE (server_id, kind)
        ) STRICT;
        -- One value of a song, artist or album, by a key all devices share.
        CREATE TABLE device_sync_record (
          sync_id TEXT NOT NULL REFERENCES device_sync(id) ON DELETE CASCADE,
          entity_type TEXT NOT NULL,
          entity_key TEXT NOT NULL,
          collection TEXT NOT NULL,
          slot TEXT NOT NULL,
          -- The version the service has; NULL value: none, or deleted.
          seq INTEGER NOT NULL,
          value TEXT,
          modified_at INTEGER NOT NULL,
          -- What the library had when both sides last agreed.
          agreed TEXT,
          -- The service's version waits for the library to take it in.
          is_waiting INTEGER NOT NULL,
          PRIMARY KEY (sync_id, entity_type, entity_key, collection, slot)
        ) STRICT, WITHOUT ROWID;
        CREATE INDEX device_sync_record_waiting ON device_sync_record(sync_id, entity_type, entity_key) WHERE is_waiting = 1;
        -- Songs, artists and albums to compare with what was agreed on.
        CREATE TABLE device_sync_change (
          sync_id TEXT NOT NULL REFERENCES device_sync(id) ON DELETE CASCADE,
          entity_type TEXT NOT NULL,
          entity_id TEXT NOT NULL,
          stamp INTEGER NOT NULL,
          PRIMARY KEY (sync_id, entity_type, entity_id)
        ) STRICT, WITHOUT ROWID;
        -- Every way a value changes leaves a note, in the same transaction.
        CREATE TRIGGER device_sync_metadata_insert AFTER INSERT ON metadata_value BEGIN
          INSERT INTO device_sync_change (sync_id, entity_type, entity_id, stamp) SELECT id, NEW.entity_type, NEW.entity_id, 1 FROM device_sync WHERE true
          ON CONFLICT DO UPDATE SET stamp = stamp + 1;
        END;
        CREATE TRIGGER device_sync_metadata_update AFTER UPDATE ON metadata_value BEGIN
          INSERT INTO device_sync_change (sync_id, entity_type, entity_id, stamp) SELECT id, NEW.entity_type, NEW.entity_id, 1 FROM device_sync WHERE true
          ON CONFLICT DO UPDATE SET stamp = stamp + 1;
        END;
        CREATE TRIGGER device_sync_metadata_delete AFTER DELETE ON metadata_value BEGIN
          INSERT INTO device_sync_change (sync_id, entity_type, entity_id, stamp) SELECT id, OLD.entity_type, OLD.entity_id, 1 FROM device_sync WHERE true
          ON CONFLICT DO UPDATE SET stamp = stamp + 1;
        END;
        CREATE TRIGGER device_sync_resource_insert AFTER INSERT ON resource_link BEGIN
          INSERT INTO device_sync_change (sync_id, entity_type, entity_id, stamp) SELECT id, NEW.owner_type, NEW.owner_id, 1 FROM device_sync WHERE true
          ON CONFLICT DO UPDATE SET stamp = stamp + 1;
        END;
        CREATE TRIGGER device_sync_resource_update AFTER UPDATE ON resource_link BEGIN
          INSERT INTO device_sync_change (sync_id, entity_type, entity_id, stamp) SELECT id, NEW.owner_type, NEW.owner_id, 1 FROM device_sync WHERE true
          ON CONFLICT DO UPDATE SET stamp = stamp + 1;
        END;
        CREATE TRIGGER device_sync_resource_delete AFTER DELETE ON resource_link BEGIN
          INSERT INTO device_sync_change (sync_id, entity_type, entity_id, stamp) SELECT id, OLD.owner_type, OLD.owner_id, 1 FROM device_sync WHERE true
          ON CONFLICT DO UPDATE SET stamp = stamp + 1;
        END;
        CREATE TRIGGER device_sync_track_file AFTER UPDATE OF media_asset_id ON track BEGIN
          INSERT INTO device_sync_change (sync_id, entity_type, entity_id, stamp) SELECT id, 'track', NEW.id, 1 FROM device_sync WHERE true
          ON CONFLICT DO UPDATE SET stamp = stamp + 1;
        END;
        CREATE TRIGGER device_sync_artist_name AFTER UPDATE OF canonical_name, disambiguation ON artist BEGIN
          INSERT INTO device_sync_change (sync_id, entity_type, entity_id, stamp) SELECT id, 'artist', NEW.id, 1 FROM device_sync WHERE true
          ON CONFLICT DO UPDATE SET stamp = stamp + 1;
        END;
        CREATE TRIGGER device_sync_album_key AFTER UPDATE OF canonical_key ON album BEGIN
          INSERT INTO device_sync_change (sync_id, entity_type, entity_id, stamp) SELECT id, 'album', NEW.id, 1 FROM device_sync WHERE true
          ON CONFLICT DO UPDATE SET stamp = stamp + 1;
        END;
        -- What left the library was not taken back: it waits for its return.
        CREATE TRIGGER device_sync_song_gone AFTER DELETE ON media_location WHEN OLD.kind = 'remote' BEGIN
          UPDATE device_sync_record SET agreed = NULL, is_waiting = value IS NOT NULL
          WHERE entity_type = 'track' AND entity_key = OLD.remote_item_id
            AND sync_id IN (SELECT id FROM device_sync WHERE server_id = OLD.server_id);
        END;
        CREATE TRIGGER device_sync_artist_gone AFTER DELETE ON artist BEGIN
          UPDATE device_sync_record SET agreed = NULL, is_waiting = value IS NOT NULL
          WHERE entity_type = 'artist' AND entity_key = OLD.canonical_name || CASE OLD.disambiguation WHEN '' THEN '' ELSE char(31) || OLD.disambiguation END
            AND sync_id IN (SELECT id FROM device_sync);
        END;
        CREATE TRIGGER device_sync_artist_renamed AFTER UPDATE OF canonical_name, disambiguation ON artist BEGIN
          UPDATE device_sync_record SET agreed = NULL, is_waiting = value IS NOT NULL
          WHERE entity_type = 'artist' AND entity_key = OLD.canonical_name || CASE OLD.disambiguation WHEN '' THEN '' ELSE char(31) || OLD.disambiguation END
            AND sync_id IN (SELECT id FROM device_sync);
        END;
        CREATE TRIGGER device_sync_album_gone AFTER DELETE ON album BEGIN
          UPDATE device_sync_record SET agreed = NULL, is_waiting = value IS NOT NULL
          WHERE entity_type = 'album' AND entity_key = OLD.canonical_key
            AND sync_id IN (SELECT id FROM device_sync);
        END;
        CREATE TRIGGER device_sync_album_renamed AFTER UPDATE OF canonical_key ON album BEGIN
          UPDATE device_sync_record SET agreed = NULL, is_waiting = value IS NOT NULL
          WHERE entity_type = 'album' AND entity_key = OLD.canonical_key
            AND sync_id IN (SELECT id FROM device_sync);
        END;
        """)
    }
}
