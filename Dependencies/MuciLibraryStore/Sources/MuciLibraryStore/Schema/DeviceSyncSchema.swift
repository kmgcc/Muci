import Foundation

/// The tables behind `DeviceSync`, and the triggers that note what changed.
/// Part of version 2; both `Schema.create` and its upgrade step run this. Once
/// that is released, a change belongs in a step of its own.
enum DeviceSyncSchema {
    static let version2 = tables + notes.joined(separator: "\n") + "\n" + departures

    private static let tables = """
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
      -- When the user let it begin; NULL: connected and nothing more.
      started_at INTEGER,
      -- When everything here was last compared.
      compared_at INTEGER,
      synced_at INTEGER,
      UNIQUE (server_id, kind)
    ) STRICT;
    -- One value of a song or another entity, by a key all devices share.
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
      -- The service's version waits for the library to take it in, if only
      -- because of songs that are not here.
      is_waiting INTEGER NOT NULL,
      PRIMARY KEY (sync_id, entity_type, entity_key, collection, slot)
    ) STRICT, WITHOUT ROWID;
    CREATE INDEX device_sync_record_waiting ON device_sync_record(sync_id, entity_type, entity_key) WHERE is_waiting = 1;
    -- What to compare with what was agreed on.
    CREATE TABLE device_sync_change (
      sync_id TEXT NOT NULL REFERENCES device_sync(id) ON DELETE CASCADE,
      entity_type TEXT NOT NULL,
      entity_id TEXT NOT NULL,
      stamp INTEGER NOT NULL,
      -- When it last changed here; NULL: not known.
      changed_at INTEGER,
      PRIMARY KEY (sync_id, entity_type, entity_id)
    ) STRICT, WITHOUT ROWID;
    -- What other devices counted of a song. It is part of `track_stats`, and
    -- stays when the service is disconnected so that it is not added again.
    CREATE TABLE track_stats_elsewhere (
      track_id TEXT NOT NULL REFERENCES track(id) ON DELETE CASCADE,
      device TEXT NOT NULL,
      play_count INTEGER NOT NULL,
      complete_play_count INTEGER NOT NULL,
      skip_count INTEGER NOT NULL,
      quick_skip_count INTEGER NOT NULL,
      total_played_ms INTEGER NOT NULL,
      PRIMARY KEY (track_id, device)
    ) STRICT, WITHOUT ROWID;

    """

    /// Every way a value changes leaves a note, in the same transaction.
    private static let notes: [String] = {
        func note(_ name: String, _ event: String, _ table: String, when: String = "", from: String = "device_sync d WHERE true", _ entities: [(type: String, id: String)]) -> String {
            """
            CREATE TRIGGER device_sync_\(name) AFTER \(event) ON \(table)\(when.isEmpty ? "" : " WHEN " + when) BEGIN
            \(entities.map { entity in
                """
                  INSERT INTO device_sync_change (sync_id, entity_type, entity_id, stamp, changed_at)
                  SELECT d.id, \(entity.type), \(entity.id), 1, CAST(unixepoch('subsec') * 1000 AS INTEGER) FROM \(from)
                  ON CONFLICT DO UPDATE SET stamp = stamp + 1, changed_at = excluded.changed_at;
                """
            }.joined(separator: "\n"))
            END;
            """
        }
        /// `$` stands for the row.
        func all(_ name: String, _ table: String, when: String = "", from: String = "device_sync d WHERE true", _ entities: [(type: String, id: String)],
                 _ events: [(name: String, event: String)] = [("insert", "INSERT"), ("update", "UPDATE"), ("delete", "DELETE")]) -> [String] {
            events.map { kind in
                let row = kind.event == "DELETE" ? "OLD" : "NEW"
                func filled(_ text: String) -> String { text.replacingOccurrences(of: "$", with: row) }
                return note("\(name)_\(kind.name)", kind.event, table, when: filled(when), from: filled(from), entities.map { (filled($0.type), filled($0.id)) })
            }
        }
        let songOfFile = "device_sync d JOIN track t ON t.media_asset_id = $.media_asset_id WHERE true"
        return [
            all("metadata", "metadata_value", [("$.entity_type", "$.entity_id")]),
            all("resource", "resource_link", [("$.owner_type", "$.owner_id")]),
            all("motion", "motion_link", [("$.owner_type", "$.owner_id")]),
            all("song_match", "track_external_id", [("'track'", "$.owner_id")]),
            all("entity_match", "entity_external_id", [("$.owner_type", "$.owner_id")]),
            // Not the score, which follows from the plays.
            all("stats", "track_stats", [("'track'", "$.track_id")], [("insert", "INSERT"), ("update", """
                UPDATE OF play_count, complete_play_count, skip_count, quick_skip_count, total_played_ms, counted_from, like_state
                """)]),
            all("play", "playback_event", when: "$.event_uuid IS NOT NULL", [("'play'", "$.event_uuid")], [("insert", "INSERT"), ("delete", "DELETE")]),
            all("order", "collection_order", [("'order'", "$.scope_type || ':' || $.scope_id")]),
            all("position", "collection_custom_position", [("'order'", "$.scope_type || ':' || $.scope_id")]),
            all("number", "album_track_number", [("'album'", "$.album_id")]),
            all("version", "recording_version", [("'track'", "$.track_id")]),
            all("separation", "recording_separation", [("'track'", "$.track_id"), ("'track'", "$.other_id")], [("insert", "INSERT"), ("delete", "DELETE")]),
            all("removed", "server_removed_item", [("'removed'", "$.remote_item_id")], [("insert", "INSERT"), ("delete", "DELETE")]),
            all("analysis", "audio_analysis", from: songOfFile, [("'track'", "t.id")]),
            all("alignment", "motion_alignment", from: songOfFile, [("'track'", "t.id")]),
            all("playlist", "server_playlist", [("'playlist'", "$.playlist_id")], [("insert", "INSERT"), ("update", "UPDATE OF remote_playlist_id")]),
            [note("track_file", "UPDATE OF media_asset_id", "track", [("'track'", "NEW.id")]),
             note("artist_name", "UPDATE OF canonical_name, disambiguation", "artist", [("'artist'", "NEW.id")]),
             note("album_key", "UPDATE OF canonical_key", "album", [("'album'", "NEW.id")])],
        ].flatMap { $0 }
    }()

    /// What left the library was not taken back: it waits for its return.
    private static let departures: String = {
        func gone(_ name: String, _ event: String, _ table: String, when: String = "", type: String, key: String, scope: String = "true") -> String {
            """
            CREATE TRIGGER device_sync_\(name) AFTER \(event) ON \(table)\(when.isEmpty ? "" : " WHEN " + when) BEGIN
              UPDATE device_sync_record SET agreed = NULL, is_waiting = value IS NOT NULL
              WHERE (entity_type = '\(type)' AND entity_key = \(key) OR entity_type = 'order' AND entity_key = '\(type)/' || \(key))
                AND sync_id IN (SELECT id FROM device_sync WHERE \(scope));
            END;
            """
        }
        let artist = "(OLD.canonical_name || CASE OLD.disambiguation WHEN '' THEN '' ELSE char(31) || OLD.disambiguation END)"
        return [
            gone("song_gone", "DELETE", "media_location", when: "OLD.kind = 'remote'", type: "track", key: "OLD.remote_item_id", scope: "server_id = OLD.server_id"),
            gone("artist_gone", "DELETE", "artist", type: "artist", key: artist),
            gone("artist_renamed", "UPDATE OF canonical_name, disambiguation", "artist", type: "artist", key: artist),
            gone("album_gone", "DELETE", "album", type: "album", key: "OLD.canonical_key"),
            gone("album_renamed", "UPDATE OF canonical_key", "album", type: "album", key: "OLD.canonical_key"),
            gone("playlist_gone", "DELETE", "server_playlist", when: "OLD.remote_playlist_id IS NOT NULL", type: "playlist", key: "OLD.remote_playlist_id",
                 scope: "server_id = OLD.server_id"),
        ].joined(separator: "\n")
    }()
}
