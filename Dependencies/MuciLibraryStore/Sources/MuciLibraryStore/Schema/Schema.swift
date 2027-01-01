import GRDB

/// The whole library database (design §3) in its current version. Databases
/// of earlier versions are brought here by `SchemaUpgrade`; libraries in the
/// old JSON format are migrated into a new database.
enum Schema {
    static let applicationID: Int32 = 0x4D55_4349 // "MUCI"

    /// The provenance column group of design §5.5, shared by
    /// metadata_value, resource_link and motion_link.
    private static let provenanceColumns = """
      origin TEXT NOT NULL CHECK (origin IN ('user','user_file','embedded','local_file','network','inferred','generated','legacy','unknown')),
      selected_by TEXT NOT NULL CHECK (selected_by IN ('user','auto')),
      provider TEXT NOT NULL DEFAULT '',
      provider_item_id TEXT,
      source_url TEXT,
      confidence REAL,
      match_kind TEXT,
      recorded_at INTEGER,
      raw_source TEXT
    """

    static func create(_ db: Database) throws {
        try db.execute(sql: """
        -- Library ---------------------------------------------------------
        CREATE TABLE library (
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
        CREATE TABLE library_setting (key TEXT PRIMARY KEY, value ANY) STRICT;

        -- Media -----------------------------------------------------------
        CREATE TABLE media_asset (
          id TEXT PRIMARY KEY,
          kind TEXT NOT NULL CHECK (kind IN ('file','program')),
          original_file_name TEXT NOT NULL,
          format TEXT, codec TEXT, bitrate INTEGER, sample_rate REAL, bit_depth INTEGER,
          channels INTEGER, decoded_sample_rate REAL, is_lossless INTEGER,
          byte_size INTEGER NOT NULL,
          content_digest TEXT,
          segment_preferences TEXT
        ) STRICT;

        CREATE TABLE source (
          id TEXT PRIMARY KEY,
          kind TEXT NOT NULL CHECK (kind IN ('directory','file')),
          display_name TEXT NOT NULL,
          root_bookmark BLOB,
          last_known_path TEXT,
          volume_uuid TEXT,
          monitor_policy TEXT NOT NULL,
          status TEXT NOT NULL,
          fsevents_last_event_id INTEGER,
          fsevents_device_uuid TEXT,
          last_reconciled_at INTEGER,
          updated_seq INTEGER NOT NULL DEFAULT 0,
          created_at INTEGER
        ) STRICT;
        CREATE TABLE source_excluded_path (
          source_id TEXT NOT NULL REFERENCES source(id) ON DELETE CASCADE,
          relative_path TEXT NOT NULL,
          PRIMARY KEY (source_id, relative_path)
        ) STRICT, WITHOUT ROWID;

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

        CREATE TABLE media_location (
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
        CREATE UNIQUE INDEX media_location_primary ON media_location(media_asset_id) WHERE is_primary = 1;
        CREATE UNIQUE INDEX media_location_path ON media_location(source_id, relative_path) WHERE source_id IS NOT NULL;
        CREATE UNIQUE INDEX media_location_managed ON media_location(managed_path) WHERE managed_path IS NOT NULL;
        CREATE UNIQUE INDEX media_location_remote ON media_location(server_id, remote_item_id) WHERE server_id IS NOT NULL;
        CREATE INDEX media_location_identity ON media_location(volume_uuid, file_id);
        CREATE INDEX media_location_asset ON media_location(media_asset_id);

        CREATE TABLE media_companion (
          media_asset_id TEXT NOT NULL REFERENCES media_asset(id) ON DELETE CASCADE,
          role TEXT NOT NULL,
          managed_path TEXT,
          source_id TEXT REFERENCES source(id) ON DELETE SET NULL,
          relative_path TEXT,
          file_bookmark BLOB,
          volume_uuid TEXT, file_id INTEGER, size INTEGER, mtime_ns INTEGER,
          PRIMARY KEY (media_asset_id, role)
        ) STRICT, WITHOUT ROWID;
        CREATE INDEX media_companion_source ON media_companion(source_id);

        CREATE TABLE track_segment_state (
          media_asset_id TEXT NOT NULL REFERENCES media_asset(id) ON DELETE CASCADE,
          segment_index INTEGER NOT NULL,
          state TEXT NOT NULL CHECK (state IN ('removed')),
          PRIMARY KEY (media_asset_id, segment_index)
        ) STRICT, WITHOUT ROWID;

        -- Entities --------------------------------------------------------
        CREATE TABLE artist (
          id TEXT PRIMARY KEY,
          canonical_name TEXT NOT NULL,
          disambiguation TEXT NOT NULL DEFAULT '',
          display_name TEXT NOT NULL,
          sort_name BLOB NOT NULL,
          updated_seq INTEGER NOT NULL DEFAULT 0,
          created_at INTEGER,
          -- Last user change to the entry itself (name, artwork): v1 `updatedAt`, the "recently updated" sort.
          updated_at INTEGER,
          UNIQUE (canonical_name, disambiguation)
        ) STRICT;

        CREATE TABLE album (
          id TEXT PRIMARY KEY,
          canonical_key TEXT NOT NULL UNIQUE,
          display_title TEXT NOT NULL,
          artist_display TEXT NOT NULL DEFAULT '',
          primary_artist_canonical_name TEXT NOT NULL DEFAULT '',
          -- ICU collation keys of the library's collation locale (§8.4).
          title_sort BLOB NOT NULL DEFAULT x'',
          artist_sort BLOB NOT NULL DEFAULT x'',
          year INTEGER,
          loudness_unified INTEGER,
          updated_seq INTEGER NOT NULL DEFAULT 0,
          created_at INTEGER,
          -- As artist.updated_at.
          updated_at INTEGER
        ) STRICT;

        CREATE INDEX album_title_sort ON album(title_sort, id);
        CREATE INDEX album_artist_sort ON album(artist_sort, title_sort, id);
        CREATE INDEX artist_sort_name ON artist(sort_name, id);

        CREATE TABLE track (
          id TEXT PRIMARY KEY,
          media_asset_id TEXT NOT NULL REFERENCES media_asset(id) ON DELETE RESTRICT,
          segment_index INTEGER, segment_start INTEGER, segment_length INTEGER,
          segment_timescale INTEGER, segment_area TEXT,
          album_id TEXT REFERENCES album(id) ON DELETE SET NULL,
          title TEXT NOT NULL,
          artist_display TEXT NOT NULL,
          album_title TEXT NOT NULL,
          album_artist_display TEXT,
          title_sort BLOB NOT NULL,
          artist_sort BLOB NOT NULL DEFAULT x'',
          album_sort BLOB NOT NULL DEFAULT x'',
          track_number INTEGER, disc_number INTEGER, year INTEGER,
          genre TEXT, release_date TEXT,
          duration_ms INTEGER NOT NULL,
          availability TEXT NOT NULL,
          has_lyrics INTEGER NOT NULL DEFAULT 0,
          has_artwork INTEGER NOT NULL DEFAULT 0,
          has_motion INTEGER NOT NULL DEFAULT 0,
          added_at INTEGER NOT NULL,
          imported_at INTEGER,
          import_fingerprint TEXT,
          import_content_digest TEXT,
          lyrics_offset_ms INTEGER NOT NULL DEFAULT 0,
          updated_seq INTEGER NOT NULL,
          search_seq INTEGER NOT NULL,
          CHECK ((segment_index IS NULL) = (segment_start IS NULL))
        ) STRICT;
        CREATE INDEX track_album ON track(album_id, disc_number, track_number);
        CREATE INDEX track_added ON track(added_at, title_sort, id);
        -- Ties: title, then ID.
        -- availability last: "playable only" stays a covering scan.
        CREATE INDEX track_title_sort ON track(title_sort, id, availability);
        CREATE INDEX track_artist_sort ON track(artist_sort, title_sort, id, availability);
        CREATE INDEX track_album_sort ON track(album_sort, title_sort, id);
        CREATE INDEX track_media ON track(media_asset_id);
        CREATE INDEX track_search_seq ON track(search_seq);
        CREATE INDEX track_unavailable ON track(availability) WHERE availability != 'available';

        CREATE TABLE metadata_value (
          entity_type TEXT NOT NULL CHECK (entity_type IN ('track','artist','album')),
          entity_id TEXT NOT NULL,
          field TEXT NOT NULL,
          value ANY,
          \(provenanceColumns),
          PRIMARY KEY (entity_type, entity_id, field, selected_by, origin, provider)
        ) STRICT, WITHOUT ROWID;
        CREATE UNIQUE INDEX metadata_value_user ON metadata_value(entity_type, entity_id, field) WHERE selected_by = 'user';

        CREATE TABLE track_artist (
          track_id TEXT NOT NULL REFERENCES track(id) ON DELETE CASCADE,
          role TEXT NOT NULL,
          position INTEGER NOT NULL,
          artist_id TEXT NOT NULL REFERENCES artist(id) ON DELETE RESTRICT,
          credited_name TEXT NOT NULL,
          PRIMARY KEY (track_id, role, position)
        ) STRICT, WITHOUT ROWID;
        CREATE INDEX track_artist_artist ON track_artist(artist_id, track_id);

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
        CREATE TABLE track_external_id (
          owner_id TEXT NOT NULL REFERENCES track(id) ON DELETE CASCADE,
          provider TEXT NOT NULL,
          value TEXT NOT NULL,
          PRIMARY KEY (owner_id, provider)
        ) STRICT, WITHOUT ROWID;
        CREATE TABLE entity_external_id (
          owner_type TEXT NOT NULL CHECK (owner_type IN ('artist','album')),
          owner_id TEXT NOT NULL,
          provider TEXT NOT NULL,
          value TEXT NOT NULL,
          PRIMARY KEY (owner_type, owner_id, provider)
        ) STRICT, WITHOUT ROWID;

        CREATE TABLE track_stats (
          track_id TEXT PRIMARY KEY REFERENCES track(id) ON DELETE CASCADE,
          play_count INTEGER NOT NULL DEFAULT 0,
          complete_play_count INTEGER NOT NULL DEFAULT 0,
          skip_count INTEGER NOT NULL DEFAULT 0,
          quick_skip_count INTEGER NOT NULL DEFAULT 0,
          total_played_ms INTEGER NOT NULL DEFAULT 0,
          last_played_at INTEGER, last_completed_at INTEGER, last_skipped_at INTEGER,
          like_state TEXT NOT NULL DEFAULT 'none',
          preference_score REAL,
          counted_from INTEGER,
          -- When `like_state` last became what it is; NULL: before version 2.
          like_changed_at INTEGER
        ) STRICT;
        CREATE INDEX track_stats_last_played ON track_stats(last_played_at);
        CREATE INDEX track_stats_preference ON track_stats(preference_score);

        CREATE TABLE album_track_number (
          album_id TEXT NOT NULL REFERENCES album(id) ON DELETE CASCADE,
          track_id TEXT NOT NULL REFERENCES track(id) ON DELETE CASCADE,
          number INTEGER NOT NULL,
          PRIMARY KEY (album_id, track_id)
        ) STRICT, WITHOUT ROWID;
        CREATE INDEX album_track_number_track ON album_track_number(track_id);

        -- Playlists and ordering -----------------------------------------
        CREATE TABLE playlist (
          id TEXT PRIMARY KEY,
          name TEXT NOT NULL,
          description TEXT,
          artwork_mode TEXT NOT NULL CHECK (artwork_mode IN ('custom','generated','none')),
          generated_artwork_signature TEXT,
          updated_seq INTEGER NOT NULL DEFAULT 0,
          created_at INTEGER,
          -- When its name, description, own cover or songs last changed.
          updated_at INTEGER
        ) STRICT;
        -- A song may be in a playlist more than once.
        CREATE TABLE playlist_entry (
          id INTEGER PRIMARY KEY,
          playlist_id TEXT NOT NULL REFERENCES playlist(id) ON DELETE CASCADE,
          track_id TEXT NOT NULL REFERENCES track(id) ON DELETE CASCADE,
          position INTEGER NOT NULL,
          added_at INTEGER,
          manual INTEGER NOT NULL
        ) STRICT;
        CREATE INDEX playlist_entry_member ON playlist_entry(playlist_id, track_id);
        CREATE INDEX playlist_entry_position ON playlist_entry(playlist_id, position);
        CREATE INDEX playlist_entry_track ON playlist_entry(track_id);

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

        CREATE TABLE playlist_source_binding (
          id TEXT PRIMARY KEY,
          playlist_id TEXT NOT NULL REFERENCES playlist(id) ON DELETE CASCADE,
          source_id TEXT NOT NULL REFERENCES source(id) ON DELETE CASCADE,
          relative_path TEXT NOT NULL DEFAULT '',
          monitor_policy TEXT NOT NULL,
          created_at INTEGER
        ) STRICT;
        CREATE INDEX playlist_source_binding_playlist ON playlist_source_binding(playlist_id);
        CREATE INDEX playlist_source_binding_source ON playlist_source_binding(source_id);
        -- The folders that brought a song into a playlist.
        CREATE TABLE playlist_entry_source (
          playlist_id TEXT NOT NULL REFERENCES playlist(id) ON DELETE CASCADE,
          track_id TEXT NOT NULL REFERENCES track(id) ON DELETE CASCADE,
          binding_id TEXT NOT NULL REFERENCES playlist_source_binding(id) ON DELETE CASCADE,
          PRIMARY KEY (playlist_id, track_id, binding_id)
        ) STRICT, WITHOUT ROWID;
        CREATE INDEX playlist_entry_source_binding ON playlist_entry_source(binding_id);
        CREATE INDEX playlist_entry_source_track ON playlist_entry_source(track_id);
        CREATE TABLE binding_exclusion (
          binding_id TEXT NOT NULL REFERENCES playlist_source_binding(id) ON DELETE CASCADE,
          track_id TEXT NOT NULL REFERENCES track(id) ON DELETE CASCADE,
          PRIMARY KEY (binding_id, track_id)
        ) STRICT, WITHOUT ROWID;
        CREATE INDEX binding_exclusion_track ON binding_exclusion(track_id);
        CREATE TABLE playlist_exclusion (
          playlist_id TEXT NOT NULL REFERENCES playlist(id) ON DELETE CASCADE,
          track_id TEXT NOT NULL REFERENCES track(id) ON DELETE CASCADE,
          PRIMARY KEY (playlist_id, track_id)
        ) STRICT, WITHOUT ROWID;
        CREATE INDEX playlist_exclusion_track ON playlist_exclusion(track_id);

        CREATE TABLE collection_order (
          scope_type TEXT NOT NULL,
          scope_id TEXT NOT NULL DEFAULT '',
          sort_key TEXT NOT NULL,
          sort_order TEXT NOT NULL,
          PRIMARY KEY (scope_type, scope_id)
        ) STRICT, WITHOUT ROWID;
        CREATE TABLE collection_custom_position (
          scope_type TEXT NOT NULL,
          scope_id TEXT NOT NULL DEFAULT '',
          item_id TEXT NOT NULL,
          position INTEGER NOT NULL,
          PRIMARY KEY (scope_type, scope_id, item_id)
        ) STRICT, WITHOUT ROWID;

        -- Sync rules ------------------------------------------------------
        CREATE TABLE ignore_rule (
          id TEXT PRIMARY KEY,
          volume_uuid TEXT, file_id INTEGER, partial_digest TEXT,
          last_known_path TEXT,
          reason TEXT,
          created_at INTEGER
        ) STRICT;
        CREATE TABLE conversion_record (
          id TEXT PRIMARY KEY,
          source_path TEXT,
          source_identity TEXT,
          output_media_asset_id TEXT REFERENCES media_asset(id) ON DELETE SET NULL,
          track_id TEXT REFERENCES track(id) ON DELETE SET NULL,
          state TEXT NOT NULL,
          error TEXT,
          cover_resource TEXT,
          payload TEXT
        ) STRICT;
        CREATE INDEX conversion_record_track ON conversion_record(track_id);
        CREATE INDEX conversion_record_output ON conversion_record(output_media_asset_id);

        -- Resources (design §6, §7) ---------------------------------------
        CREATE TABLE resource (
          hash TEXT PRIMARY KEY,
          kind TEXT NOT NULL CHECK (kind IN ('image','lyrics')),
          storage TEXT NOT NULL CHECK (storage IN ('file','inline')),
          ext TEXT NOT NULL,
          mime TEXT,
          byte_size INTEGER NOT NULL,
          original_file_name TEXT,
          width INTEGER, height INTEGER
        ) STRICT;
        CREATE TABLE resource_data (
          hash TEXT PRIMARY KEY REFERENCES resource(hash) ON DELETE CASCADE,
          data BLOB NOT NULL
        ) STRICT;
        CREATE TABLE resource_link (
          owner_type TEXT NOT NULL CHECK (owner_type IN ('track','artist','album','playlist')),
          owner_id TEXT NOT NULL,
          role TEXT NOT NULL,
          resource_hash TEXT REFERENCES resource(hash) ON DELETE RESTRICT,
          format TEXT,
          \(provenanceColumns),
          PRIMARY KEY (owner_type, owner_id, role),
          CHECK (resource_hash IS NOT NULL OR selected_by = 'user')
        ) STRICT, WITHOUT ROWID;
        CREATE INDEX resource_link_hash ON resource_link(resource_hash);
        CREATE TABLE resource_variant (
          hash TEXT NOT NULL REFERENCES resource(hash) ON DELETE CASCADE,
          variant TEXT NOT NULL,
          data BLOB NOT NULL,
          width INTEGER, height INTEGER,
          PRIMARY KEY (hash, variant)
        ) STRICT, WITHOUT ROWID;
        CREATE TABLE artwork_color (
          hash TEXT PRIMARY KEY REFERENCES resource(hash) ON DELETE CASCADE,
          colors TEXT NOT NULL
        ) STRICT;

        CREATE TABLE motion_artwork (
          hash TEXT PRIMARY KEY,
          ext TEXT NOT NULL,
          byte_size INTEGER NOT NULL,
          width INTEGER, height INTEGER, duration_ms INTEGER,
          created_at INTEGER
        ) STRICT;
        CREATE TABLE motion_link (
          owner_type TEXT NOT NULL CHECK (owner_type IN ('track','album')),
          owner_id TEXT NOT NULL,
          variant TEXT NOT NULL,
          motion_hash TEXT REFERENCES motion_artwork(hash) ON DELETE RESTRICT,
          loop_start_ms INTEGER, loop_duration_ms INTEGER,
          \(provenanceColumns),
          PRIMARY KEY (owner_type, owner_id, variant),
          CHECK (motion_hash IS NOT NULL OR selected_by = 'user')
        ) STRICT, WITHOUT ROWID;
        CREATE INDEX motion_link_hash ON motion_link(motion_hash);

        -- History and analysis --------------------------------------------
        CREATE TABLE playback_event (
          id INTEGER PRIMARY KEY,
          track_id TEXT REFERENCES track(id) ON DELETE SET NULL,
          played_at INTEGER NOT NULL,
          played_ms INTEGER, duration_ms INTEGER,
          title TEXT, artist TEXT, album TEXT,
          outcome TEXT,
          event_uuid TEXT,
          -- Everything known about the play, so figures derived from the
          -- history can be computed anew.
          start_reason TEXT, end_reason TEXT, order_mode TEXT, placement TEXT, queue_source TEXT,
          ended_at INTEGER, end_position_ms INTEGER, furthest_ms INTEGER, seeked INTEGER, utc_offset_s INTEGER,
          -- The server's song that was heard; NULL: a file of the library's
          -- own. Stays when the song or its server leaves the library.
          server_id TEXT,
          remote_item_id TEXT
        ) STRICT;
        CREATE UNIQUE INDEX playback_event_uuid ON playback_event(event_uuid) WHERE event_uuid IS NOT NULL;
        CREATE INDEX playback_event_played ON playback_event(played_at);
        CREATE INDEX playback_event_track ON playback_event(track_id, played_at);
        -- D11: analysis and motion alignment are modelled apart.
        CREATE TABLE audio_analysis (
          media_asset_id TEXT NOT NULL REFERENCES media_asset(id) ON DELETE CASCADE,
          segment_key TEXT NOT NULL DEFAULT '',
          kind TEXT NOT NULL,
          algorithm_version INTEGER NOT NULL,
          input_size INTEGER, input_mtime_ns INTEGER, input_digest TEXT,
          "values" BLOB,
          analyzed_at INTEGER,
          PRIMARY KEY (media_asset_id, segment_key, kind)
        ) STRICT, WITHOUT ROWID;
        CREATE TABLE motion_alignment (
          media_asset_id TEXT NOT NULL REFERENCES media_asset(id) ON DELETE CASCADE,
          segment_key TEXT NOT NULL DEFAULT '',
          motion_hash TEXT NOT NULL REFERENCES motion_artwork(hash) ON DELETE CASCADE,
          algorithm_version INTEGER NOT NULL,
          input_size INTEGER, input_mtime_ns INTEGER, input_digest TEXT,
          offset_ms INTEGER,
          matched INTEGER NOT NULL,
          confidence REAL,
          analyzed_at INTEGER,
          PRIMARY KEY (media_asset_id, segment_key, motion_hash)
        ) STRICT, WITHOUT ROWID;
        CREATE INDEX motion_alignment_motion ON motion_alignment(motion_hash);
        CREATE TABLE enrichment_record (
          query_key TEXT PRIMARY KEY,
          entity_type TEXT NOT NULL,
          payload TEXT NOT NULL,
          fetched_at INTEGER,
          -- The song a completed catalog lookup was for.
          scan_key TEXT
        ) STRICT;

        -- Other devices ----------------------------------------------------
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

        -- Run state -------------------------------------------------------
        CREATE TABLE pending_file_operation (
          id TEXT PRIMARY KEY,
          kind TEXT NOT NULL,
          state TEXT NOT NULL,
          payload TEXT NOT NULL,
          attempts INTEGER NOT NULL DEFAULT 0,
          last_error TEXT,
          not_before INTEGER,
          created_at INTEGER, updated_at INTEGER
        ) STRICT;
        CREATE TABLE background_job (
          id TEXT PRIMARY KEY,
          kind TEXT NOT NULL,
          target_type TEXT, target_id TEXT,
          state TEXT NOT NULL,
          priority INTEGER NOT NULL DEFAULT 0,
          attempts INTEGER NOT NULL DEFAULT 0,
          next_attempt_at INTEGER,
          lease_generation TEXT, lease_expires_at INTEGER,
          payload TEXT, result TEXT, last_error TEXT,
          created_at INTEGER NOT NULL, updated_at INTEGER
        ) STRICT;
        CREATE INDEX background_job_ready ON background_job(state, next_attempt_at, priority);
        CREATE INDEX background_job_target ON background_job(kind, target_id);
        CREATE UNIQUE INDEX background_job_active ON background_job(kind, target_type, target_id)
          WHERE state IN ('queued','running') AND target_id IS NOT NULL;
        CREATE TABLE background_job_item (
          job_id TEXT NOT NULL REFERENCES background_job(id) ON DELETE CASCADE,
          seq INTEGER NOT NULL,
          input TEXT NOT NULL,
          state TEXT NOT NULL CHECK (state IN ('succeeded','failed','skipped')),
          track_id TEXT, media_asset_id TEXT,
          error TEXT,
          PRIMARY KEY (job_id, seq)
        ) STRICT, WITHOUT ROWID;
        CREATE INDEX background_job_item_state ON background_job_item(job_id, state);
        CREATE TABLE change_tombstone (
          seq INTEGER NOT NULL,
          entity_type TEXT NOT NULL,
          entity_id TEXT NOT NULL
        ) STRICT;
        CREATE INDEX change_tombstone_seq ON change_tombstone(seq);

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

        -- Invariants kept by the database (design §3.5) --------------------
        CREATE TRIGGER media_location_mode_insert BEFORE INSERT ON media_location
        WHEN NEW.kind != 'remote' AND NEW.kind != (SELECT mode FROM library)
        BEGIN SELECT RAISE(ABORT, 'location kind does not match library mode'); END;
        CREATE TRIGGER track_delete_cleanup AFTER DELETE ON track BEGIN
          DELETE FROM metadata_value WHERE entity_type = 'track' AND entity_id = OLD.id;
          DELETE FROM resource_link WHERE owner_type = 'track' AND owner_id = OLD.id;
          DELETE FROM motion_link WHERE owner_type = 'track' AND owner_id = OLD.id;
        END;
        CREATE TRIGGER track_delete_enrichment AFTER DELETE ON track BEGIN
          DELETE FROM enrichment_record WHERE query_key = 'track:' || OLD.id;
          DELETE FROM background_job WHERE target_type = 'track' AND target_id = OLD.id AND state IN ('queued', 'failed');
        END;
        CREATE TRIGGER album_delete_cleanup AFTER DELETE ON album BEGIN
          DELETE FROM metadata_value WHERE entity_type = 'album' AND entity_id = OLD.id;
          DELETE FROM resource_link WHERE owner_type = 'album' AND owner_id = OLD.id;
          DELETE FROM motion_link WHERE owner_type = 'album' AND owner_id = OLD.id;
          DELETE FROM entity_external_id WHERE owner_type = 'album' AND owner_id = OLD.id;
        END;
        CREATE TRIGGER artist_delete_cleanup AFTER DELETE ON artist BEGIN
          DELETE FROM metadata_value WHERE entity_type = 'artist' AND entity_id = OLD.id;
          DELETE FROM resource_link WHERE owner_type = 'artist' AND owner_id = OLD.id;
          DELETE FROM entity_external_id WHERE owner_type = 'artist' AND owner_id = OLD.id;
        END;
        CREATE TRIGGER playlist_entry_delete_cleanup AFTER DELETE ON playlist_entry
        WHEN NOT EXISTS (SELECT 1 FROM playlist_entry WHERE playlist_id = OLD.playlist_id AND track_id = OLD.track_id) BEGIN
          DELETE FROM playlist_entry_source WHERE playlist_id = OLD.playlist_id AND track_id = OLD.track_id;
        END;
        CREATE TRIGGER playlist_delete_cleanup AFTER DELETE ON playlist BEGIN
          DELETE FROM resource_link WHERE owner_type = 'playlist' AND owner_id = OLD.id;
          DELETE FROM collection_order WHERE scope_type = 'playlist' AND scope_id = OLD.id;
        END;

        -- Migration bookkeeping (dropped after commit, design §14) ---------
        CREATE TABLE migration_state (
          key TEXT PRIMARY KEY,
          value ANY
        ) STRICT;
        CREATE TABLE migration_source_item (
          relative_path TEXT PRIMARY KEY,
          size INTEGER, mtime_ns INTEGER, file_id INTEGER
        ) STRICT, WITHOUT ROWID;
        """)
    }
}
