import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// provenance-audit §4: one case per mapping row, including the edge cases
/// (user cleared a field, user chose "no artwork" / "no motion artwork",
/// imported video, lyrics matched to a provider result).
@Suite struct LegacyMigration {
    private func write(_ root: URL, _ path: String, _ json: Any) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: json).write(to: url)
    }

    private func bytes(_ root: URL, _ path: String, _ text: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func track(_ id: String, title: String, extra: [String: Any]) -> [String: Any] {
        var fileID = Data(count: 16)
        fileID[0] = 42
        var meta: [String: Any] = [
            "id": id, "title": title, "artist": "Artist A", "album": "Album One", "duration": 200.0,
            "addedAt": "2026-01-01T00:00:00Z", "availability": "available",
            "artistCredits": [["id": UUID().uuidString, "canonicalName": "artist a", "displayName": "Artist A", "role": "primary"]],
            "mediaLocator": ["kind": "referenced", "referenced": [
                "lastKnownPath": "/music/\(id).mp3", "primarySourceID": "S1", "primaryLocationID": UUID().uuidString,
                "fingerprint": ["fileSize": 10, "modifiedAt": 1.0,
                                "identity": ["volumeUUID": "VOL", "resourceIdentifierArchive": fileID.base64EncodedString()]],
            ]],
            "preferenceStats": ["playCount": 3],
        ]
        meta.merge(extra) { $1 }
        return meta
    }

    private func makeLegacyLibrary() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("legacy-\(UUID().uuidString)")
        try write(root, "library.json", ["schemaVersion": 1, "libraryID": "LIB-1", "mode": "referenced", "displayName": "Old"])
        try write(root, "Sources/S1/source.json", ["id": "S1", "mode": "directory", "displayName": "Music", "lastKnownPath": "/music",
                                                "playlistBindings": [["id": "B1", "playlistID": "P1", "relativePath": "Folder/Deep", "monitorPolicy": "on"]]])
        try write(root, "Artists/A1/meta.json", ["id": "A1", "canonicalName": "artist a", "displayName": "Artist A",
                                                  "metadataSource": "qqmusic", "description": "Bio", "manuallyEditedFields": ["description"]])
        try write(root, "Albums/AL1/meta.json", ["id": "AL1", "canonicalKey": "album one", "displayTitle": "Album One", "primaryArtistCanonicalName": "artist a"])

        // T1: user title over an embedded tag, user-edited releaseDate, network
        // genre, user-selected artwork, user lyrics, imported motion video.
        try write(root, "Tracks/T1/meta.json", track("T1", title: "Song", extra: [
            "embeddedMetadataSnapshot": ["title": "Song (tag)", "capturedAt": "2026-01-01T00:00:00Z"],
            "userMetadataOverride": ["editedAt": "2026-02-01T00:00:00Z", "title": "Song", "manuallyEditedFields": ["releaseDate", "lyrics"]],
            "releaseDate": "2020", "metadataSource": "qqmusic", "genreTags": ["Pop"],
            "artworkIsUserSelected": true, "artworkFileName": "artwork.jpg", "ttmlLyricsFileName": "lyrics.ttml",
            "motionArtwork": ["isUserSelected": true, "assets": [[
                "kind": "square", "relativePath": "Tracks/T1/motion-square-a.mp4", "sourceURL": "importedVideo:VID-1", "startTime": 1.0, "duration": 5.0,
            ]]],
        ]))
        try bytes(root, "Tracks/T1/artwork.jpg", "not really a jpeg")
        try bytes(root, "Tracks/T1/lyrics.ttml", "<tt>mine</tt>")
        try bytes(root, "Tracks/T1/motion-square-a.mp4", "video")

        // T2: user chose "no artwork"; lyrics equal to a provider result; user
        // chose "no motion artwork".
        try write(root, "Tracks/T2/meta.json", track("T2", title: "Other", extra: [
            "artworkIsUserSelected": true, "ttmlLyricsFileName": "lyrics.ttml",
            "enrichmentSuggestions": [["id": "SG-1", "source": "folder-inference", "album": "Album One", "compilation": true,
                                       "confidence": 0.6, "createdAt": "2026-01-02T00:00:00Z"]],
        ]))
        try bytes(root, "Tracks/T2/lyrics.ttml", "<tt>from provider</tt>\n")
        try write(root, "Enrichment/Records/r2.json", [
            "version": 1, "updatedAt": "2026-03-01T00:00:00Z", "assets": [],
            "query": ["key": "track:T2", "title": "Other", "artist": "Artist A", "album": "Album One", "duration": 200.0],
            "results": [["source": "amllDB", "songID": "S-9", "lyricsTTML": "<tt>from provider</tt>"]],
            "manualMotionSelection": ["source": "manual", "motion": []],
        ])

        // D8: external playback. X has a user-chosen artwork; Y only an automatic one.
        try write(root, "Cache/ExternalPlayback/records.json", [
            "appleMusic:pid:X": ["stableKey": "appleMusic:pid:X", "artworkSource": "manualOverride", "networkArtworkFileName": "x.img",
                                 "effective": ["title": "Ext", "artist": "Someone"], "input": ["duration": 100.0], "updatedAt": "2026-04-01T00:00:00Z"],
            "appleMusic:pid:Y": ["stableKey": "appleMusic:pid:Y", "artworkSource": "appleMusicArtwork", "networkArtworkFileName": "y.img",
                                 "effective": ["title": "Auto"], "input": ["duration": 90.0]],
        ])
        try bytes(root, "Cache/ExternalPlayback/Artwork/x.img", "user picked")
        try bytes(root, "Cache/ExternalPlayback/Artwork/y.img", "auto")
        // Album motion of albums outside the library: one user choice, one automatic.
        try write(root, "Enrichment/Albums/a.json", ["identity": "named:elsewhere\u{0}someone", "isUserSelected": true, "updatedAt": "2026-04-02T00:00:00Z",
                                                     "assets": [["kind": "square", "relativePath": "AlbumAssets/a/square.mp4", "sourceURL": "importedVideo:V2",
                                                                 "startTime": 0.0, "duration": 3.0]]])
        try bytes(root, "Enrichment/AlbumAssets/a/square.mp4", "elsewhere video")
        try write(root, "Enrichment/Albums/b.json", ["identity": "apple:999", "isUserSelected": false, "assets": []])

        // D11: loudness of T1 matches its file (10 bytes, mtime 1 s); T2's does not.
        try write(root, "Cache/Loudness/T1.json", ["cacheRecordVersion": 3, "analyzedAt": 700000000.0,
                                                   "fileIdentity": ["fileSize": 10, "modificationTimeNanoseconds": 1_000_000_000]])
        try write(root, "Cache/Loudness/T2.json", ["cacheRecordVersion": 3, "fileIdentity": ["fileSize": 11, "modificationTimeNanoseconds": 1_000_000_000]])
        // Alignment of T1's imported video ("video" = 5 bytes), song mtime in reference-date seconds.
        try write(root, "Enrichment/MotionAlignment/T1.json", ["videoPath": "/old/place/Old Library/Tracks/T1/motion-square-a.mp4",
                                                               "video": ["size": 5, "modified": 1.0], "offset": 1.25,
                                                               "song": ["size": 10, "modified": 1.0 - Date.timeIntervalBetween1970AndReferenceDate]])
        // D10: an unfinished job continues, a finished one is history; a stray user file is listed.
        // Import look-ups: T1 is half done, T2 finished, one song is gone.
        try write(root, "Enrichment/ImportTasks.json", [
            "T1", ["query": "q", "parts": ["lyrics": "completed", "cover": "queued"]],
            "T2", ["query": "q", "parts": ["lyrics": "completed", "cover": "skipped"]],
            "GONE", ["query": "q", "parts": ["cover": "queued"]],
        ] as [Any])
        try write(root, "Enrichment/completion-v1.json", ["scanned": ["T2": "key"]])
        try write(root, "Settings/automation-jobs.json", ["jobs": [["id": "J1", "kind": "lyricsFetch", "state": "running", "createdAt": "2026-04-03T00:00:00Z"],
                                                                   ["id": "J2", "kind": "sourceScan", "state": "completed", "createdAt": "2026-04-03T00:00:00Z"]]])
        try bytes(root, "Albums/AL1/old-cover.jpg", "orphan")

        try write(root, "Playlists/P1.json", ["id": "P1", "name": "Mix", "headerArtworkSource": "custom",
                                               "items": [["trackID": "T2"], ["trackID": "GONE"], ["trackID": "T1"]]])
        try write(root, "Playlists/P2.json", ["id": "P2", "name": "Arranged", "trackSortKey": "custom", "trackSortOrder": "descending",
                                               "items": [["trackID": "T2"], ["trackID": "T1"]], "customTrackOrder": ["GONE", "T1"]])
        try bytes(root, "Playlists/P1_custom.png", "png bytes")
        return root
    }

    @Test func mapsEveryProvenanceRule() throws {
        let legacy = try makeLegacyLibrary()
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("target-\(UUID().uuidString).muci-migrating")
        let globalRoot = FileManager.default.temporaryDirectory.appendingPathComponent("global-\(UUID().uuidString)")
        let overrides = FileManager.default.temporaryDirectory.appendingPathComponent("overrides-\(UUID().uuidString).json")
        // v1 UserDefaults overrides: a title fix and lyrics cleared on purpose.
        try JSONSerialization.data(withJSONObject: ["appleMusic:pid:Y": ["title": "Fixed", "manuallySelectedLyrics": "", "lyricsTimeOffsetMs": 250.0,
                                                                         "updatedAt": 700000000.0]]).write(to: overrides)
        defer {
            for url in [legacy, target, globalRoot, overrides] { try? FileManager.default.removeItem(at: url) }
        }
        let migrator = LegacyMigrator(legacyRoot: legacy, targetRoot: target, globalRoot: globalRoot, externalOverrides: overrides)
        let report = try migrator.run()
        #expect(report.failures.isEmpty, "\(report.checks)")
        #expect(report.anomalies["playlist.orphanItem"]?.count == 1)
        #expect(report.checks["effective_values"] == "ok" && report.checks["history_fields"] == "ok" && report.checks["stats_fields"] == "ok")
        #expect(report.checks["sidecar_coverage"] == "ok")
        // D10 accounting.
        #expect(report.unmigratedUserFiles == ["Albums/AL1/old-cover.jpg"])
        #expect(report.dropped["log.automationJob.completed"] == 1)
        #expect(report.dropped["cache.externalPlaybackRecord"] == 1 && report.dropped["cache.externalPlaybackArtwork"] == 1)
        #expect(report.dropped["cache.externalAlbumMotion"] == 1)
        #expect(report.dropped["analysis.loudness.stale"] == 1)

        // D8: global store holds user choices only, with their files.
        try GlobalStore(rootURL: globalRoot).pool.read { db in
            let artwork = try Row.fetchOne(db, sql: "SELECT * FROM external_resource_link WHERE owner_key = 'appleMusic:pid:X' AND role = 'artwork'")
            #expect(artwork?["origin"] == "user_file" && artwork?["resource_hash"] != nil)
            #expect(try String.fetchOne(db, sql: "SELECT title FROM external_item WHERE key = 'appleMusic:pid:X'") == "Ext")
            #expect(try String.fetchOne(db, sql: "SELECT value FROM external_value WHERE key = 'appleMusic:pid:Y' AND field = 'title'") == "Fixed")
            #expect(try Int.fetchOne(db, sql: "SELECT value FROM external_value WHERE key = 'appleMusic:pid:Y' AND field = 'lyricsTimeOffsetMs'") == 250)
            let cleared = try Row.fetchOne(db, sql: "SELECT * FROM external_resource_link WHERE owner_key = 'appleMusic:pid:Y' AND role = 'lyrics.ttml'")
            #expect(cleared != nil && (cleared?["resource_hash"] as String?) == nil)
            let motion = try Row.fetchOne(db, sql: "SELECT * FROM external_motion_link WHERE owner_key = ?", arguments: ["named:elsewhere\u{0}someone"])
            #expect(motion?["origin"] == "user_file" && motion?["motion_hash"] != nil)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM external_resource_link WHERE owner_key = 'appleMusic:pid:Y' AND role = 'artwork'") == 0)
        }

        let pool = try LibraryStore(rootURL: target).pool
        try pool.read { db in
            func meta(_ id: String, _ field: String, _ origin: String) throws -> Row? {
                try Row.fetchOne(db, sql: "SELECT * FROM metadata_value WHERE entity_id = ? AND field = ? AND origin = ?", arguments: [id, field, origin])
            }
            func link(_ owner: String, _ role: String) throws -> Row? {
                try Row.fetchOne(db, sql: "SELECT * FROM resource_link WHERE owner_id = ? AND role = ?", arguments: [owner, role])
            }
            // A playlist that followed one folder does not follow the whole source.
            #expect(try String.fetchOne(db, sql: "SELECT relative_path FROM playlist_source_binding WHERE id = 'B1'") == "Folder/Deep")
            // Layers of one field side by side.
            #expect(try meta("T1", "title", "embedded")?["value"] == "Song (tag)")
            // D7: v1 values the user did not set are kept as `legacy`, with the reason.
            #expect(try meta("T1", "title", "legacy") == nil)
            #expect(try meta("T2", "title", "legacy")?["raw_source"] == "v1.sidecar;noEmbeddedSnapshot")
            #expect(try meta("T1", "artist", "legacy")?["raw_source"] == "v1.sidecar;notInEmbedded;metadataSource=qqmusic")
            #expect(try meta("T1", "genreTags", "legacy")?["provider"] == "qqmusic")
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM metadata_value WHERE origin = 'unknown'") == 0)
            // v1 suggestions rank below tags as `inferred`.
            let suggestion = try meta("T2", "compilation", "inferred")
            #expect(suggestion?["value"] == true && suggestion?["provider"] == "folder-inference" && suggestion?["confidence"] == 0.6)
            #expect(try meta("T1", "title", "user")?["value"] == "Song")
            #expect(try meta("T1", "title", "user")?["recorded_at"] == Int64(1_769_904_000_000))
            // Edited in place: value from the sidecar, provenance user.
            #expect(try meta("T1", "releaseDate", "user")?["value"] == "2020")
            let genre = try meta("T1", "genreTags", "network")
            #expect(genre?["provider"] == "qqmusic")
            #expect(try meta("A1", "description", "user")?["value"] == "Bio")
            // Credit linked to the artist by canonical name, not by credit ID.
            #expect(try String.fetchOne(db, sql: "SELECT artist_id FROM track_artist WHERE track_id = 'T1'") == "A1")

            // Static artwork: user selected, and user selected "none".
            #expect(try link("T1", "artwork")?["selected_by"] == "user")
            #expect(try link("T1", "artwork")?["raw_source"] == "artworkIsUserSelected:true")
            let none = try link("T2", "artwork")
            #expect(none != nil && (none?["resource_hash"] as String?) == nil && none?["selected_by"] == "user")

            // Lyrics: user choice; provider match.
            #expect(try link("T1", "lyrics.ttml")?["selected_by"] == "user")
            let matched = try link("T2", "lyrics.ttml")
            #expect(matched?["origin"] == "network" && matched?["provider"] == "amllDB" && matched?["provider_item_id"] == "S-9")

            // Motion: imported video; user "none" for both variants.
            let video = try Row.fetchOne(db, sql: "SELECT * FROM motion_link WHERE owner_id = 'T1'")
            #expect(video?["origin"] == "user_file" && video?["selected_by"] == "user" && video?["loop_start_ms"] == 1000)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM motion_link WHERE owner_id = 'T2' AND motion_hash IS NULL AND selected_by = 'user'") == 2)

            // Playlist order (orphan dropped) and custom header artwork.
            #expect(try String.fetchAll(db, sql: "SELECT track_id FROM playlist_entry WHERE playlist_id = 'P1' ORDER BY position") == ["T2", "T1"])
            // v1 shows P2 as T2, T1: its custom order descending, with the
            // song it does not place on top. Positions run the other way.
            #expect(try String.fetchAll(db, sql: "SELECT track_id FROM playlist_entry WHERE playlist_id = 'P2' ORDER BY position") == ["T1", "T2"])
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM collection_custom_position WHERE scope_type = 'playlist'") == 0)
            let header = try link("P1", "playlist.custom")
            #expect(header?["origin"] == "user_file" && header?["selected_by"] == "user")

            // D11: loudness keyed by asset and input identity; alignment by video hash.
            let loudness = try Row.fetchOne(db, sql: "SELECT * FROM audio_analysis WHERE media_asset_id = 'T1' AND kind = 'loudness'")
            #expect(loudness?["algorithm_version"] == 3 && loudness?["input_size"] == 10 && loudness?["segment_key"] == "")
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM audio_analysis WHERE media_asset_id = 'T2'") == 0)
            let alignment = try Row.fetchOne(db, sql: "SELECT * FROM motion_alignment WHERE media_asset_id = 'T1'")
            #expect(alignment?["offset_ms"] == 1250 && (alignment?["motion_hash"] as String?) == (video?["motion_hash"] as String?))
            // D10: unfinished import look-ups continue; unfinished automation jobs do not.
            #expect(try String.fetchAll(db, sql: "SELECT kind || ':' || target_id FROM background_job") == ["enrich.track:T1"])
            #expect(try String.fetchAll(db, sql: "SELECT query_key FROM enrichment_record WHERE scan_key IS NOT NULL") == ["track:T2"])

            // Migration is recorded on the library, never as an origin.
            #expect(try String.fetchOne(db, sql: "SELECT migrated_from FROM library") == "v1:LIB-1")
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM library WHERE id = 'LIB-1'") == 1)
        }
    }

    /// v1's cached scores are dropped; the history, and the totals of songs
    /// without one, give new ones. Counts and likes stay.
    @Test func scoresComeFromTheHistory() throws {
        let legacy = try makeLegacyLibrary()
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("target-\(UUID().uuidString).muci-migrating")
        let globalRoot = FileManager.default.temporaryDirectory.appendingPathComponent("global-\(UUID().uuidString)")
        defer { for url in [legacy, target, globalRoot] { try? FileManager.default.removeItem(at: url) } }

        let now = Int64(Date().timeIntervalSince1970)
        func daysAgo(_ days: Int64) -> Int64 { now - days * 86_400 }
        func iso(_ seconds: Int64) -> String { ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: Double(seconds))) }
        let heard = UUID(), unrecorded = UUID(), unplayed = UUID()
        // Every song lasts 200 s.
        try write(legacy, "Tracks/\(heard.uuidString)/meta.json", track(heard.uuidString, title: "Heard", extra: ["preferenceStats": [
            "playCount": 2, "completePlayCount": 1, "skipCount": 1, "totalPlayedSeconds": 300.0, "lastPlayedAt": iso(daysAgo(1)),
            "manualLikeState": "liked", "preferenceScoreCache": 99.0, "effectiveWeightCache": 9.0,
        ]]))
        try write(legacy, "Tracks/\(unrecorded.uuidString)/meta.json", track(unrecorded.uuidString, title: "Unrecorded", extra: ["preferenceStats": [
            "playCount": 3, "totalPlayedSeconds": 600.0, "lastPlayedAt": iso(daysAgo(45)), "preferenceScoreCache": -5.0,
        ]]))
        try write(legacy, "Tracks/\(unplayed.uuidString)/meta.json", track(unplayed.uuidString, title: "Unplayed", extra: ["preferenceStats": [
            "playCount": 0, "preferenceScoreCache": 42.0,
        ]]))
        let folder = legacy.appendingPathComponent("PlaybackHistory", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let history = try DatabaseQueue(path: folder.appendingPathComponent("PlaybackHistory.sqlite").path)
        try history.write { db in
            func blob(_ id: UUID) -> Data { withUnsafeBytes(of: id.uuid) { Data($0) } }
            try db.execute(sql: """
                CREATE TABLE ZPLAYBACKHISTORYRECORD (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER, ZDURATION FLOAT, ZPLAYEDAT TIMESTAMP,
                  ZPLAYEDSECONDS FLOAT, ZALBUM VARCHAR, ZARTIST VARCHAR, ZTITLE VARCHAR, ZID BLOB, ZTRACKID BLOB)
                """)
            for (at, seconds) in [(daysAgo(2), 200.0), (daysAgo(1), 100.0)] {
                try db.execute(sql: """
                    INSERT INTO ZPLAYBACKHISTORYRECORD (Z_ENT, Z_OPT, ZDURATION, ZPLAYEDAT, ZPLAYEDSECONDS, ZALBUM, ZARTIST, ZTITLE, ZID, ZTRACKID)
                    VALUES (1, 1, 200, ?, ?, 'Album One', 'Artist A', 'Heard', ?, ?)
                    """, arguments: [Double(at) - Date.timeIntervalBetween1970AndReferenceDate, seconds, blob(UUID()), blob(heard)])
            }
        }
        try history.close()

        let report = try LegacyMigrator(legacyRoot: legacy, targetRoot: target, globalRoot: globalRoot).run()
        #expect(report.failures.isEmpty, "\(report.checks)")
        #expect(report.counts["history"] == 2)

        let store = try LibraryStore(rootURL: target)
        defer { try? store.close() }
        let today = try #require(try store.pool.read { db in
            try Int64.fetchOne(db, sql: "SELECT value FROM library_setting WHERE key = ?", arguments: [ListeningScore.daySetting])
        })
        let offset = Int64(TimeZone.current.secondsFromGMT())
        func expected(_ plays: [(at: Int64, songs: Double)]) -> Double {
            ListeningScore.value(plays.map { (day: ListeningScore.day($0.at * 1000, utcOffset: offset), songs: $0.songs) }, today: today)
        }
        let stats = try store.trackStats([heard, unrecorded, unplayed].map(\.uuidString))
        let first = try #require(stats[heard.uuidString]), second = try #require(stats[unrecorded.uuidString])
        #expect(abs((first.preferenceScore ?? -1) - expected([(daysAgo(2), 1), (daysAgo(1), 0.5)])) < 0.001)
        // No rows: all of it counts on the day the song was last played.
        #expect(abs((second.preferenceScore ?? -1) - expected([(daysAgo(45), 3)])) < 0.001)
        #expect(stats[unplayed.uuidString]?.preferenceScore == 0)
        #expect(first.playCount == 2 && first.completePlayCount == 1 && first.skipCount == 1 && first.totalPlayedMs == 300_000)
        #expect(first.like == .liked)
    }

    /// The year v1 shows comes from the user, the tags or a suggestion when no release date is known.
    @Test func keepsTheYearOfEverySource() throws {
        let legacy = try makeLegacyLibrary()
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("target-\(UUID().uuidString).muci-migrating")
        let globalRoot = FileManager.default.temporaryDirectory.appendingPathComponent("global-\(UUID().uuidString)")
        defer {
            for url in [legacy, target, globalRoot] { try? FileManager.default.removeItem(at: url) }
        }
        let captured = "2026-01-01T00:00:00Z"
        let suggestions: [[String: Any]] = [
            ["id": UUID().uuidString, "source": "folder-inference", "releaseYear": 1970, "confidence": 0.2, "createdAt": captured],
            ["id": UUID().uuidString, "source": "folder-inference", "releaseYear": 1980, "confidence": 0.7, "createdAt": captured],
        ]
        let cases: [(expected: Int?, extra: [String: Any])] = [
            (1999, ["embeddedMetadataSnapshot": ["releaseYear": 2001, "capturedAt": captured],
                    "userMetadataOverride": ["releaseYear": 1999, "manuallyEditedFields": ["releaseYear"], "editedAt": captured]]),
            (2001, ["embeddedMetadataSnapshot": ["releaseYear": 2001, "capturedAt": captured], "enrichmentSuggestions": suggestions]),
            (1980, ["enrichmentSuggestions": suggestions]),
            (2020, ["embeddedMetadataSnapshot": ["releaseYear": 2001, "capturedAt": captured], "releaseDate": "2020-05-01T00:00:00Z"]),
            (nil, ["embeddedMetadataSnapshot": ["releaseYear": 2001, "capturedAt": captured],
                   "userMetadataOverride": ["manuallyEditedFields": ["releaseYear"], "editedAt": captured]]),
        ]
        var expected: [String: Int?] = [:]
        for item in cases {
            let id = UUID().uuidString
            expected[id] = item.expected
            try write(legacy, "Tracks/\(id)/meta.json", track(id, title: "Year", extra: item.extra))
        }
        let report = try LegacyMigrator(legacyRoot: legacy, targetRoot: target, globalRoot: globalRoot).run()
        #expect(report.failures.isEmpty, "\(report.checks)")
        let store = try LibraryStore(rootURL: target)
        defer { try? store.pool.close() }
        try store.pool.read { db in
            for (id, year) in expected {
                let stored = try Int.fetchOne(db, sql: "SELECT year FROM track WHERE id = ?", arguments: [id])
                #expect(stored == year)
            }
        }
    }

    /// Every list opens as v1 showed it, whatever direction a custom order
    /// was saved with.
    @Test func customOrdersOpenAsTheyWereShown() throws {
        let legacy = try makeLegacyLibrary()
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("target-\(UUID().uuidString).muci-migrating")
        let globalRoot = FileManager.default.temporaryDirectory.appendingPathComponent("global-\(UUID().uuidString)")
        defer {
            for url in [legacy, target, globalRoot] { try? FileManager.default.removeItem(at: url) }
        }
        for id in ["A", "B", "C", "D"] { try write(legacy, "Tracks/\(id)/meta.json", track(id, title: id, extra: ["album": "Sorted"])) }
        // C and D joined after the order was made, D last.
        let items: [[String: Any]] = [["trackID": "A", "addedAt": "2026-01-01T00:00:00Z"], ["trackID": "B", "addedAt": "2026-01-02T00:00:00Z"],
                                      ["trackID": "D", "addedAt": "2026-01-04T00:00:00Z"], ["trackID": "C", "addedAt": "2026-01-03T00:00:00Z"]]
        func playlist(_ id: String, _ extra: [String: Any]) throws {
            try write(legacy, "Playlists/\(id).json", ["id": id, "name": id, "items": items].merging(extra) { $1 })
        }
        try playlist("Down", ["trackSortKey": "custom", "trackSortOrder": "descending", "customTrackOrder": ["B", "A"]])
        try playlist("Up", ["trackSortKey": "custom", "trackSortOrder": "ascending", "customTrackOrder": ["B", "A"]])
        try playlist("Titled", ["trackSortKey": "title", "trackSortOrder": "descending", "customTrackOrder": ["B", "A", "D", "C"]])
        try playlist("Listed", ["trackSortKey": "custom", "trackSortOrder": "descending"])
        try write(legacy, "Settings/ordering.json", [
            "allPlaylists": ["sortKey": "custom", "sortOrder": "descending", "customItemOrder": ["Titled", "Up", "Down", "Listed"]],
            "allAlbums": ["sortKey": "playCountTotal", "sortOrder": "ascending"], "allArtists": ["sortKey": "playCountTotal", "sortOrder": "ascending"],
        ])

        let report = try LegacyMigrator(legacyRoot: legacy, targetRoot: target, globalRoot: globalRoot).run()
        #expect(report.failures.isEmpty, "\(report.checks)")
        let store = try LibraryStore(rootURL: target)
        defer { try? store.pool.close() }
        func shown(_ playlist: String) throws -> [String] {
            let order = try store.trackOrder(for: .playlist(playlist))
            return try store.trackIDs(scope: .playlist(playlist), sort: order.sort, ascending: order.ascending).value
        }
        #expect(try shown("Down") == ["D", "C", "B", "A"])
        #expect(try shown("Up") == ["B", "A", "C", "D"])
        #expect(try shown("Titled") == ["D", "C", "B", "A"])
        #expect(try store.playlistTrackIDs("Titled") == ["B", "A", "D", "C"])
        #expect(try shown("Listed") == ["A", "B", "D", "C"])
        let lists = try #require(try store.collectionOrder(.allPlaylists, as: PlaylistSort.self))
        #expect(try store.playlists(sortedBy: lists.sort, ascending: lists.ascending).value.map(\.id).prefix(4) == ["Titled", "Up", "Down", "Listed"])
        #expect(try store.collectionOrder(.allAlbums, as: AlbumSort.self) == CollectionOrder(sort: .playCountTotal, ascending: false))
        #expect(try store.collectionOrder(.allArtists, as: ArtistSort.self) == CollectionOrder(sort: .playCountTotal, ascending: true))
    }

    /// Two songs converted from one NCM file: v1 recorded that file as the
    /// source membership of both.
    @Test func twoSongsOfOneNCMFileShareItsPath() throws {
        let legacy = try makeLegacyLibrary()
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("target-\(UUID().uuidString).muci-migrating")
        let globalRoot = FileManager.default.temporaryDirectory.appendingPathComponent("global-\(UUID().uuidString)")
        defer {
            for url in [legacy, target, globalRoot] { try? FileManager.default.removeItem(at: url) }
        }
        for (id, audio) in [("T3", "NCM/song.mp3"), ("T4", "NCM/song (2).mp3")] {
            var meta = track(id, title: "Converted", extra: [:])
            var locator = try #require(meta["mediaLocator"] as? [String: Any])
            var referenced = try #require(locator["referenced"] as? [String: Any])
            referenced["lastKnownPath"] = "/music/\(audio)"
            referenced["sourceMemberships"] = [["sourceID": "S1", "relativePath": "NCM/song.ncm"]]
            referenced["ncmSourceIdentity"] = ["path": "/music/NCM/song.ncm", "fileSize": 9]
            locator["referenced"] = referenced
            meta["mediaLocator"] = locator
            try write(legacy, "Tracks/\(id)/meta.json", meta)
        }
        func migrate() throws -> MigrationReport {
            try LegacyMigrator(legacyRoot: legacy, targetRoot: target, globalRoot: globalRoot).run()
        }
        func places() throws -> [String] {
            let store = try LibraryStore(rootURL: target)
            defer { try? store.pool.close() }
            return try store.pool.read { db in
                try String.fetchAll(db, sql: """
                    SELECT t.id || '|' || coalesce(l.relative_path, '') || '|' || l.last_known_path
                    FROM track t JOIN media_location l ON l.media_asset_id = t.media_asset_id AND l.is_primary = 1
                    WHERE t.id IN ('T3', 'T4') ORDER BY t.id
                    """)
            }
        }

        let report = try migrate()
        #expect(report.failures.isEmpty, "\(report.checks)")
        #expect(report.anomalies["location.duplicatePath"]?.count == 1)
        #expect(try places() == ["T3|NCM/song.ncm|/music/NCM/song.mp3", "T4|NCM/song (2).mp3|/music/NCM/song (2).mp3"])

        // Any other path is still a wrong membership.
        do {
            let store = try LibraryStore(rootURL: target)
            try store.pool.write { db in try db.execute(sql: "UPDATE media_location SET relative_path = 'NCM/other.mp3' WHERE media_asset_id = 'T4'") }
            try store.pool.close()
        }
        #expect(try migrate().failures.contains("sidecar_coverage"))

        // The holder leaves the old library while paused: the other song takes its path.
        try FileManager.default.removeItem(at: legacy.appendingPathComponent("Tracks/T3"))
        let again = try migrate()
        #expect(again.failures.isEmpty, "\(again.checks)")
        #expect(try places() == ["T4|NCM/song.ncm|/music/NCM/song (2).mp3"])
    }

    @Test func verifiesScannedPlaceholderAndLegacyEdgeCases() throws {
        let legacy = try makeLegacyLibrary()
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("target-\(UUID().uuidString).muci-migrating")
        let globalRoot = FileManager.default.temporaryDirectory.appendingPathComponent("global-\(UUID().uuidString)")
        defer {
            for url in [legacy, target, globalRoot] { try? FileManager.default.removeItem(at: url) }
        }

        // C-1: scanned track with no Enrichment/Records/*.json creates a '{}' placeholder row.
        try write(legacy, "Tracks/T_SCAN/meta.json", track("T_SCAN", title: "Scanned", extra: [:]))
        try write(legacy, "Enrichment/completion-v1.json", ["scanned": ["T2": "key", "T_SCAN": "key"]])

        // C-2: pre-preferenceStats sidecar carrying only playCount.
        var oldStats = track("T_OLDSTATS", title: "Legacy Stats", extra: ["playCount": 7])
        oldStats.removeValue(forKey: "preferenceStats")
        try write(legacy, "Tracks/T_OLDSTATS/meta.json", oldStats)

        // C-2: missing user-selected files already recorded as anomalies.
        try write(legacy, "Playlists/P_MISSING.json", ["id": "P_MISSING", "name": "Missing Cover", "headerArtworkSource": "custom", "items": []])
        try write(legacy, "Tracks/T_MISS_LYRICS/meta.json", track("T_MISS_LYRICS", title: "Missing Lyrics", extra: [
            "userMetadataOverride": ["manuallyEditedFields": ["lyrics"]],
            "ttmlLyricsFileName": "missing.ttml",
        ]))
        try write(legacy, "Tracks/T_MISS_MOTION/meta.json", track("T_MISS_MOTION", title: "Missing Motion", extra: [
            "motionArtwork": ["isUserSelected": true, "assets": [[
                "kind": "square", "relativePath": "Tracks/T_MISS_MOTION/missing.mp4", "sourceURL": "importedVideo:VID-M",
            ]]],
        ]))

        // C-2: untrimmed/empty fields normalize identically to TrackColumns.
        try write(legacy, "Tracks/T_RAW_FIELDS/meta.json", track("T_RAW_FIELDS", title: "  Trimmed  ", extra: [
            "releaseDate": "",
            "genreTags": ["", "   ", "Jazz"],
        ]))
        try write(legacy, "Tracks/T_BLANK_TITLE/meta.json", track("T_BLANK_TITLE", title: "   ", extra: [:]))

        let report = try LegacyMigrator(legacyRoot: legacy, targetRoot: target, globalRoot: globalRoot).run()
        #expect(report.failures.isEmpty, "\(report.checks)")
        #expect(report.anomalies["playlist.customArtworkMissing"]?.count == 1)
        #expect(report.anomalies["track.lyricsFileMissing"]?.count == 1)
        #expect(report.anomalies["motion.fileMissing"]?.count == 1)

        let store = try LibraryStore(rootURL: target)
        defer { try? store.pool.close() }
        try store.pool.read { db in
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM enrichment_record WHERE query_key = 'track:T_SCAN' AND payload = '{}' AND scan_key IS NOT NULL") == 1)
            #expect(try Int.fetchOne(db, sql: "SELECT play_count FROM track_stats WHERE track_id = 'T_OLDSTATS'") == 7)
            let raw = try Row.fetchOne(db, sql: "SELECT title, release_date, genre FROM track WHERE id = 'T_RAW_FIELDS'")
            #expect(raw?["title"] == "Trimmed")
            #expect((raw?["release_date"] as String?) == nil)
            #expect(raw?["genre"] == "Jazz")
            #expect(try String.fetchOne(db, sql: "SELECT title FROM track WHERE id = 'T_BLANK_TITLE'") == "T_BLANK_TITLE")
        }
    }

    // MARK: Damage the pre-checks let through

    /// Runs `body` with places for a new library, removed afterwards.
    private func withTarget(_ legacy: URL, _ body: (_ target: URL, _ run: () throws -> MigrationReport) throws -> Void) throws {
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("target-\(UUID().uuidString).muci-migrating")
        let globalRoot = FileManager.default.temporaryDirectory.appendingPathComponent("global-\(UUID().uuidString)")
        defer { for url in [legacy, target, globalRoot] { try? FileManager.default.removeItem(at: url) } }
        try body(target) { try LegacyMigrator(legacyRoot: legacy, targetRoot: target, globalRoot: globalRoot).run() }
    }

    private func isVerified(_ target: URL) throws -> Bool {
        let store = try LibraryStore(rootURL: target)
        defer { try? store.pool.close() }
        let phase = try store.pool.read { db in try String.fetchOne(db, sql: "SELECT value FROM migration_state WHERE key = 'phase'") }
        return phase == "verified"
    }

    @Test func unfinishedOldOperationsAreReportedAndDoNotStopTheUpgrade() throws {
        let legacy = try makeLegacyLibrary()
        try write(legacy, "Transactions/Pending/one.json", ["state": "committing"])
        try write(legacy, "Transactions/Pending/two.json", ["state": "prepared"])
        try withTarget(legacy) { target, run in
            let report = try run()
            #expect(report.failures.isEmpty, "\(report.checks)")
            // Each is counted, since the window tells how many were skipped.
            #expect(report.anomalies["transactions.pending"]?.count == 2)
            #expect(Set(report.anomalies["transactions.pending"]?.examples ?? []) == ["one.json", "two.json"])
            let verified = try isVerified(target)
            #expect(verified)
            #expect(try FileManager.default.contentsOfDirectory(atPath: legacy.appendingPathComponent("Transactions/Pending").path).count == 2)
        }
    }

    /// T2 also has enrichment, loudness, import look-ups and places in both playlists.
    @Test func damagedSongIsSkippedAndReported() throws {
        let legacy = try makeLegacyLibrary()
        try bytes(legacy, "Tracks/T2/meta.json", "{")
        try withTarget(legacy) { target, run in
            let report = try run()
            #expect(report.failures.isEmpty, "\(report.checks)")
            #expect(report.anomalies["track.unreadable"]?.count == 1)
            #expect(report.anomalies["track.unreadable"]?.examples == ["Tracks/T2/meta.json"])
            let verified = try isVerified(target)
            #expect(verified)

            let store = try LibraryStore(rootURL: target)
            defer { try? store.pool.close() }
            try store.pool.read { (db: Database) throws in
                #expect(try String.fetchAll(db, sql: "SELECT id FROM track") == ["T1"])
                for playlist in ["P1", "P2"] {
                    #expect(try String.fetchAll(db, sql: "SELECT track_id FROM playlist_entry WHERE playlist_id = ?", arguments: [playlist]) == ["T1"])
                }
            }
        }
    }

    @Test func damagedArtistAndAlbumAreRebuiltFromTheirSongs() throws {
        let legacy = try makeLegacyLibrary()
        try bytes(legacy, "Artists/A1/meta.json", "{")
        try bytes(legacy, "Albums/AL1/meta.json", "{")
        try withTarget(legacy) { target, run in
            let report = try run()
            #expect(report.failures.isEmpty, "\(report.checks)")
            // Later stages read these files again; each is one damaged file.
            let unreadable = report.anomalies.filter { $0.key.hasSuffix(".unreadable") }.mapValues(\.count)
            #expect(unreadable == ["artist.unreadable": 1, "album.unreadable": 1])
            let verified = try isVerified(target)
            #expect(verified)

            let store = try LibraryStore(rootURL: target)
            defer { try? store.pool.close() }
            try store.pool.read { (db: Database) throws in
                #expect(try String.fetchAll(db, sql: "SELECT display_name FROM artist") == ["Artist A"])
                #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM track WHERE album_id = (SELECT id FROM album WHERE display_title = 'Album One')") == 2)
            }
        }
    }

    /// Skipping damaged songs must not hide the loss of one that can be read.
    @Test func losingAReadableSongStillFailsTheCheck() throws {
        let legacy = try makeLegacyLibrary()
        try bytes(legacy, "Tracks/T3/meta.json", "{")
        try withTarget(legacy) { target, run in
            let first = try run()
            #expect(first.failures.isEmpty, "\(first.checks)")
            let store = try LibraryStore(rootURL: target)
            try store.pool.write { db in try db.execute(sql: "DELETE FROM track WHERE id = 'T2'") }
            try store.pool.close()

            // Every stage is done, so the second run only checks.
            let report = try run()
            #expect(report.failures.contains("ids.track"))
            #expect(report.checks["ids.track"] == "1 problem(s): missing T2")
            let verified = try isVerified(target)
            #expect(!verified)
        }
    }
}
