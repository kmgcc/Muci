import Foundation
import GRDB

/// design §14.5 verification. Re-reads the old library and checks each rule
/// of provenance-audit §3 directly against the new rows, instead of
/// re-running the migrator's own mapping code.
extension LegacyMigrator {
    func verify() throws {
        let fm = FileManager.default
        try checkCancelled()
        progress?(MigrationProgress(stage: "verify", done: 0, total: 0))
        func check(_ name: String, _ problems: [String]) {
            if problems.isEmpty {
                report.checks[name] = "ok"
            } else {
                report.checks[name] = "\(problems.count) problem(s): " + problems.prefix(5).joined(separator: "; ")
                report.failures.append(name)
            }
        }
        let db = store.pool

        // Integrity.
        let (integrity, foreignKeys) = try db.read { db in
            (try String.fetchAll(db, sql: "PRAGMA integrity_check"),
             try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").map { "\($0)" })
        }
        check("integrity_check", integrity == ["ok"] ? [] : integrity)
        check("foreign_key_check", foreignKeys)

        // Identity sets.
        func dirIDs(_ relative: String) -> Set<String> {
            Set(((try? fm.contentsOfDirectory(atPath: legacy.appendingPathComponent(relative).path)) ?? [])
                .filter { fm.fileExists(atPath: legacy.appendingPathComponent("\(relative)/\($0)/meta.json").path) })
        }
        for (table, relative) in [("track", "Tracks"), ("artist", "Artists"), ("album", "Albums")] {
            let old = dirIDs(relative)
            let new = Set(try db.read { db in try String.fetchAll(db, sql: "SELECT id FROM \(table)") })
            let unsupported = report.anomalies["track.unsupportedLocator"]?.count ?? 0
            // Damaged sidecars are skipped and named in the report. Read again
            // here: one that can be read and still has no row is a loss.
            let missing = old.subtracting(new).filter { id in
                autoreleasepool { (try? LJ.load(legacy.appendingPathComponent("\(relative)/\(id)/meta.json"))) != nil }
            }
            var extra = new.subtracting(old)
            // Albums v1 showed only at runtime have no sidecar (D9).
            if table == "album" {
                let keys = try db.read { db in
                    try Row.fetchAll(db, sql: "SELECT id, canonical_key FROM album").reduce(into: [String: String]()) { $0[$1["id"]] = $1["canonical_key"] }
                }
                extra = extra.filter { keys[$0].map(runtimeAlbumID) != $0 }
            }
            // Artists created from credits that had no v1 artist sidecar are expected extras.
            let expectedExtra = table == "artist" ? report.counts["artists.createdFromCredits", default: 0] : 0
            check("ids.\(table)", (table == "track" && missing.count == unsupported ? [] : missing.sorted().map { "missing \($0)" })
                  + (extra.count == expectedExtra ? [] : extra.sorted().map { "extra \($0)" }))
        }

        // D9: every track sits in the album v1 grouping gives it.
        var albumProblems: [String] = []
        let albumIDs = try db.read { db in
            try Row.fetchAll(db, sql: "SELECT canonical_key, id FROM album").reduce(into: [String: String]()) { $0[$1["canonical_key"]] = $1["id"] }
        }
        let trackAlbums = try db.read { db in
            try Row.fetchAll(db, sql: "SELECT id, coalesce(album_id, '') AS album FROM track").reduce(into: [String: String]()) { $0[$1["id"]] = $1["album"] }
        }
        for group in legacyAlbumGroups() {
            let expected = albumIDs[group.key] ?? ""
            if expected.isEmpty { albumProblems.append("no album for group \(group.key)") }
            // Tracks v1 grouped but the migration skipped are checked by ids.track.
            for track in group.trackIDs {
                if let actual = trackAlbums[track], actual != expected { albumProblems.append("\(track): \(actual) vs \(expected)") }
            }
        }
        check("albums.grouping", albumProblems)

        // Album artist as v1 shows it (the runtime group's name), and the
        // entry update time behind the "recently updated" sort.
        let groupArtists = Dictionary(legacyAlbumGroups().map { ($0.key, $0.artistDisplayName) }, uniquingKeysWith: { a, _ in a })
        var entryProblems: [String] = []
        for (table, relative) in [("artist", "Artists"), ("album", "Albums")] {
            let stored = try db.read { db in
                try Row.fetchAll(db, sql: "SELECT * FROM \(table)").reduce(into: [String: Row]()) { $0[$1["id"]] = $1 }
            }
            for name in dirIDs(relative) {
                guard let meta = try? LJ.load(legacy.appendingPathComponent("\(relative)/\(name)/meta.json")) else { continue }
                let id = meta["id"].string ?? name
                guard let row = stored[id] else { continue }
                if row["updated_at"] as Int64? != Self.entryUpdatedAt(meta) { entryProblems.append("\(table) \(id): updated_at") }
                if table == "album", let artist = groupArtists[row["canonical_key"]], row["artist_display"] != artist {
                    entryProblems.append("album \(id): artist \(row["artist_display"] as String) vs \(artist)")
                }
            }
        }
        check("entries.display", entryProblems)

        // Every sidecar field v1 shows on the album and artist pages has a
        // metadata row holding its value.
        var entryMetadataProblems: [String] = []
        for (table, relative, fields) in [("artist", "Artists", Self.artistMetadataFields), ("album", "Albums", Self.albumMetadataFields)] {
            let stored = try db.read { db in
                try Row.fetchAll(db, sql: "SELECT entity_id, field, value FROM metadata_value WHERE entity_type = ?", arguments: [table])
                    .reduce(into: [String: [DatabaseValue]]()) { $0["\($1["entity_id"] as String)\u{1}\($1["field"] as String)", default: []].append($1["value"]) }
            }
            for name in dirIDs(relative) {
                guard let meta = try? LJ.load(legacy.appendingPathComponent("\(relative)/\(name)/meta.json")) else { continue }
                let id = meta["id"].string ?? name
                let manual = Set(meta["manuallyEditedFields"].strings)
                for field in fields where meta[field].exists || manual.contains(field) {
                    let expected = meta[field].databaseValue?.databaseValue ?? .null
                    if !(stored["\(id)\u{1}\(field)"] ?? []).contains(expected) {
                        entryMetadataProblems.append("\(table) \(id): \(field)")
                    }
                }
            }
        }
        check("entries.metadata", entryMetadataProblems)

        // D7: recomputing from the source rows shows what the migration wrote.
        var columnProblems: [String] = []
        try db.read { db in
            let ids = try String.fetchAll(db, sql: "SELECT id FROM track")
            for chunk in stride(from: 0, to: ids.count, by: 500).map({ Array(ids[$0..<min($0 + 500, ids.count)]) }) {
                let candidates = try EffectiveMetadata.candidates(db, type: "track", ids: chunk, fields: TrackColumns.fields)
                let rows = try Row.fetchAll(db, sql: """
                    SELECT t.*, m.original_file_name FROM track t JOIN media_asset m ON m.id = t.media_asset_id
                    WHERE t.id IN (SELECT value FROM json_each(?))
                    """, arguments: [EffectiveMetadata.jsonArray(chunk)])
                for row in rows {
                    let id: String = row["id"]
                    let stored = TrackColumns(row: row)
                    // Fields the migration filled outside metadata rows when v1 had no source for them.
                    var fresh = TrackColumns(candidates: candidates[id] ?? [:], fileName: row["original_file_name"])
                    fresh.trackNumber = fresh.trackNumber ?? stored.trackNumber
                    fresh.discNumber = fresh.discNumber ?? stored.discNumber
                    if fresh != stored { columnProblems.append("\(id): \(Self.columnDiff(stored, fresh))") }
                }
            }
        }
        check("effective_columns", columnProblems)

        // Track flags agree with the links the resource commands keep them in step with.
        let flagProblems = try db.read { db in
            try String.fetchAll(db, sql: """
                SELECT t.id FROM track t WHERE
                  t.has_artwork != EXISTS (SELECT 1 FROM resource_link WHERE owner_type = 'track' AND owner_id = t.id AND role = 'artwork' AND resource_hash IS NOT NULL)
                  OR t.has_lyrics != EXISTS (SELECT 1 FROM resource_link WHERE owner_type = 'track' AND owner_id = t.id AND role LIKE 'lyrics.%' AND resource_hash IS NOT NULL)
                  OR t.has_motion != EXISTS (SELECT 1 FROM motion_link WHERE owner_type = 'track' AND owner_id = t.id AND motion_hash IS NOT NULL)
                """)
        }
        check("resource_flags", flagProblems)

        // Playlists, order and entries.
        var playlistProblems: [String] = []
        let tracks = Set(try db.read { db in try String.fetchAll(db, sql: "SELECT id FROM track") })
        for name in ((try? fm.contentsOfDirectory(atPath: legacy.appendingPathComponent("Playlists").path)) ?? []).sorted() where name.hasSuffix(".json") {
            guard let playlist = try? LJ.load(legacy.appendingPathComponent("Playlists/\(name)")), let id = playlist["id"].string else { continue }
            let expected = LegacyMigrator.playlistOrder(playlist, tracks: tracks)
            let actual = try db.read { db in
                try String.fetchAll(db, sql: "SELECT track_id FROM playlist_entry WHERE playlist_id = ? ORDER BY position", arguments: [id])
            }
            if expected != actual { playlistProblems.append("\(id): \(expected.count) vs \(actual.count) or order differs") }
            // Header artwork provenance.
            let mode = playlist["headerArtworkSource"].string ?? "none"
            let artworkMode = try db.read { db in try String.fetchOne(db, sql: "SELECT artwork_mode FROM playlist WHERE id = ?", arguments: [id]) }
            if artworkMode != mode { playlistProblems.append("\(id): artwork_mode \(artworkMode ?? "nil") vs \(mode)") }
            if mode == "custom" {
                let name = playlist["customHeaderArtworkFileName"].string ?? "\(id)_custom.png"
                let fileExists = fm.fileExists(atPath: legacy.appendingPathComponent("Playlists/\(name)").path)
                let link = try db.read { db in
                    try Row.fetchOne(db, sql: "SELECT origin, selected_by FROM resource_link WHERE owner_type = 'playlist' AND owner_id = ? AND role = 'playlist.custom'", arguments: [id])
                }
                if link == nil, !fileExists, (report.anomalies["playlist.customArtworkMissing"]?.count ?? 0) > 0 {
                    // Already reported as a missing v1 file anomaly.
                } else if link?["origin"] != "user_file" || link?["selected_by"] != "user" {
                    playlistProblems.append("\(id): custom artwork provenance")
                }
            }
        }
        check("playlists", playlistProblems)

        // One pass over the old sidecars, nothing kept: provenance rules
        // (provenance-audit §3), effective values (D7) and stats per field.
        var statsProblems: [String] = []
        var provenanceProblems: [String] = []
        var effectiveProblems: [String] = []
        var coverageProblems: [String] = []
        var mediaProblems: [String] = []
        var statsCompared = 0
        let images = try db.read { db in try Row.fetchAll(db, sql: "SELECT hash, ext FROM resource WHERE storage = 'file'") }
        let motions = try db.read { db in try Row.fetchAll(db, sql: "SELECT hash, ext FROM motion_artwork") }
        let total = tracks.count + images.count + motions.count
        var done = 0
        func step() throws {
            try checkCancelled()
            progress?(MigrationProgress(stage: "verify", done: done, total: total))
            done += 1
        }
        for id in dirIDs("Tracks").sorted() where tracks.contains(id) {
            try step()
            try autoreleasepool {
                guard let meta = try? LJ.load(legacy.appendingPathComponent("Tracks/\(id)/meta.json")) else { return }
                try verifyTrackProvenance(id: id, meta: meta, problems: &provenanceProblems)
                try verifyEffectiveValues(id: id, meta: meta, problems: &effectiveProblems)
                try verifyCoverage(id: id, meta: meta, problems: &coverageProblems)
                try verifyMedia(id: id, meta: meta, problems: &mediaProblems)
                statsCompared += try verifyStats(id: id, meta: meta, problems: &statsProblems)
            }
        }
        report.counts["verify.statsFieldsCompared"] = statsCompared
        check("stats_fields", statsProblems)
        check("effective_values", effectiveProblems)
        check("sidecar_coverage", coverageProblems)
        check("media", mediaProblems)
        check("history_fields", try verifyHistory(tracks: tracks))
        check("global_store", try verifyGlobalStore())

        // Resource files: every stored file still hashes to its name.
        var fileProblems: [String] = []
        for (area, name, rows) in [(store.artwork, "artwork", images), (store.motion, "motion", motions)] {
            for row in rows {
                try step()
                if !area.verify(hash: row["hash"], ext: row["ext"]) { fileProblems.append("\(name) \(row["hash"] as String)") }
            }
        }
        progress?(MigrationProgress(stage: "verify", done: total, total: total))
        check("resource_files", fileProblems)

        // Manual motion selections in enrichment records.
        try verifyManualMotion(tracks: tracks, problems: &provenanceProblems)
        try verifyTail(provenanceProblems: provenanceProblems, check: check)
    }

    private func verifyTrackProvenance(id: String, meta: LJ, problems provenanceProblems: inout [String]) throws {
            try store.pool.read { db in
                func metadata(_ field: String, origin: String) throws -> Row? {
                    try Row.fetchOne(db, sql: "SELECT value, selected_by FROM metadata_value WHERE entity_type = 'track' AND entity_id = ? AND field = ? AND origin = ?",
                                     arguments: [id, field, origin])
                }
                let override = meta["userMetadataOverride"]
                for field in Self.protectedFields(override) where field != "lyrics" {
                    if try metadata(field, origin: "user") == nil { provenanceProblems.append("\(id): user field \(field) missing") }
                }
                for (field, key) in Self.overrideKey {
                    if let value = override[key].nonEmpty, try metadata(field, origin: "user")?["value"] != value {
                        provenanceProblems.append("\(id): user value \(field) differs")
                    }
                }
                let embedded = meta["embeddedMetadataSnapshot"]
                if let title = embedded["title"].string, try metadata("title", origin: "embedded")?["value"] != title {
                    provenanceProblems.append("\(id): embedded title")
                }
                if let source = meta["metadataSource"].nonEmpty {
                    let row = try Row.fetchOne(db, sql: "SELECT value FROM metadata_value WHERE entity_type = 'track' AND entity_id = ? AND field = 'metadataSource'", arguments: [id])
                    if row?["value"] != source { provenanceProblems.append("\(id): metadataSource lost") }
                }
                let artwork = try Row.fetchOne(db, sql: "SELECT resource_hash, selected_by FROM resource_link WHERE owner_type = 'track' AND owner_id = ? AND role = 'artwork'", arguments: [id])
                switch meta["artworkIsUserSelected"].bool {
                case true?: if artwork?["selected_by"] != "user" { provenanceProblems.append("\(id): user artwork lost") }
                default: if let artwork, artwork["selected_by"] != "auto" { provenanceProblems.append("\(id): auto artwork marked user") }
                }
                if Self.protectedFields(override).contains("lyrics") {
                    let lyrics = try String.fetchAll(db, sql: "SELECT selected_by FROM resource_link WHERE owner_type = 'track' AND owner_id = ? AND role LIKE 'lyrics.%'", arguments: [id])
                    if !lyrics.contains("user") {
                        let ttml = meta["ttmlLyricsFileName"].string
                        let raw = meta["lyricsFileName"].string
                        let dir = legacy.appendingPathComponent("Tracks/\(id)")
                        let anyDeclared = ttml != nil || raw != nil
                        let anyExists = [ttml, raw].compactMap { $0 }.contains { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) }
                        if !(anyDeclared && !anyExists && (report.anomalies["track.lyricsFileMissing"]?.count ?? 0) > 0) {
                            provenanceProblems.append("\(id): user lyrics choice lost")
                        }
                    }
                }
                let motion = meta["motionArtwork"]
                let motionAssets = motion["assets"].array
                let missingRecorded = (report.anomalies["motion.fileMissing"]?.count ?? 0) > 0
                if motion["isUserSelected"].bool == true {
                    let links = try String.fetchAll(db, sql: "SELECT selected_by FROM motion_link WHERE owner_type = 'track' AND owner_id = ?", arguments: [id])
                    if !links.contains("user") && !hasOnlyMissingMotionAssets(motionAssets, missingRecorded: missingRecorded) {
                        provenanceProblems.append("\(id): user motion lost")
                    }
                }
                for asset in motionAssets where (asset["sourceURL"].string ?? "").hasPrefix("importedVideo:") && motion["isUserSelected"].bool == true {
                    let assetMissing = missingRecorded && (asset["relativePath"].string.flatMap(motionFile) == nil)
                    if assetMissing { continue }
                    let origins = try String.fetchAll(db, sql: "SELECT origin FROM motion_link WHERE owner_type = 'track' AND owner_id = ?", arguments: [id])
                    if !origins.contains("user_file") { provenanceProblems.append("\(id): imported video origin lost") }
                }
            }
    }

    private func verifyManualMotion(tracks: Set<String>, problems provenanceProblems: inout [String]) throws {
        let fm = FileManager.default
        let db = store.pool
        for name in ((try? fm.contentsOfDirectory(atPath: legacy.appendingPathComponent("Enrichment/Records").path)) ?? []) {
          try autoreleasepool {
            guard let record = try? LJ.load(legacy.appendingPathComponent("Enrichment/Records/\(name)")),
                  record["manualMotionSelection"].exists, let key = record["query"]["key"].string, key.hasPrefix("track:") else { return }
            let id = String(key.dropFirst(6)).uppercased()
            guard tracks.contains(id) else { return }
            let links = try db.read { db in
                try Row.fetchAll(db, sql: "SELECT motion_hash, selected_by FROM motion_link WHERE owner_type = 'track' AND owner_id = ?", arguments: [id])
            }
            if !links.contains(where: { $0["selected_by"] == "user" }) {
                let meta = try? LJ.load(legacy.appendingPathComponent("Tracks/\(id)/meta.json"))
                let assets = meta?["motionArtwork"]["assets"].array ?? []
                let missingRecorded = (report.anomalies["motion.fileMissing"]?.count ?? 0) > 0
                if !hasOnlyMissingMotionAssets(assets, missingRecorded: missingRecorded) {
                    provenanceProblems.append("\(id): manualMotionSelection lost")
                }
            }
            if record["manualMotionSelection"]["motion"].array.isEmpty, !links.contains(where: { ($0["motion_hash"] as String?) == nil }) {
                provenanceProblems.append("\(id): user 'no motion' lost")
            }
          }
        }
    }

    private func hasOnlyMissingMotionAssets(_ assets: [LJ], missingRecorded: Bool) -> Bool {
        missingRecorded && !assets.isEmpty && assets.allSatisfy { $0["relativePath"].string.flatMap(motionFile) == nil }
    }

    private func verifyTail(provenanceProblems: [String], check: (String, [String]) -> Void) throws {
        var provenanceProblems = provenanceProblems
        let db = store.pool
        // Enrichment payloads byte for byte (excluding retention-only '{}' scan placeholders).
        let records = try db.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM enrichment_record WHERE entity_type != 'albumMotion' AND payload != '{}'") ?? 0 }
        if records != report.counts["enrichmentRecords", default: 0] { provenanceProblems.append("enrichment records \(records)") }
        // `unknown` always carries the reason.
        let bare = try db.read { db in
            try Int.fetchOne(db, sql: """
                SELECT (SELECT count(*) FROM metadata_value WHERE origin = 'unknown' AND raw_source IS NULL)
                     + (SELECT count(*) FROM resource_link WHERE origin = 'unknown' AND raw_source IS NULL)
                     + (SELECT count(*) FROM motion_link WHERE origin = 'unknown' AND raw_source IS NULL)
                """) ?? 0
        }
        if bare > 0 { provenanceProblems.append("\(bare) unknown rows without raw_source") }
        // D7: metadata never uses `unknown`; v1 values without a source are `legacy`.
        let unknownMetadata = try db.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM metadata_value WHERE origin = 'unknown'") ?? 0 }
        if unknownMetadata > 0 { provenanceProblems.append("\(unknownMetadata) metadata rows with origin unknown") }
        let bareLegacy = try db.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM metadata_value WHERE origin = 'legacy' AND (raw_source IS NULL OR selected_by != 'auto')") ?? 0 }
        if bareLegacy > 0 { provenanceProblems.append("\(bareLegacy) legacy rows without reason or not auto") }
        // §5.5: who may decide each origin (the rule the commands enforce).
        for (rule, count) in try db.read({ db in try LibraryStore.provenanceProblems(db) }).sorted(by: { $0.key < $1.key }) {
            provenanceProblems.append("\(rule): \(count)")
        }
        check("provenance", provenanceProblems)

        // Old library unchanged since the manifest (design §14.4).
        let manifest = try db.read { db in
            try Row.fetchAll(db, sql: "SELECT relative_path, size, mtime_ns, file_id FROM migration_source_item")
                .map { StatEntry(path: $0["relative_path"], size: $0["size"], mtimeNs: $0["mtime_ns"], fileID: $0["file_id"]) }
        }
        let now = Self.statTree(legacy)
        let before = Dictionary(manifest.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        var changed: [String] = []
        for entry in now where before[entry.path] != entry { changed.append(entry.path) }
        changed += Set(before.keys).subtracting(now.map(\.path)).map { "deleted \($0)" }
        check("legacy_unchanged", changed)

        // Provenance statistics for the report.
        for table in ["metadata_value", "resource_link", "motion_link"] {
            let rows = try db.read { db in try Row.fetchAll(db, sql: "SELECT origin, selected_by, count(*) AS n FROM \(table) GROUP BY 1, 2") }
            report.provenance[table] = Dictionary(uniqueKeysWithValues: rows.map { ("\($0["origin"] as String)/\($0["selected_by"] as String)", $0["n"] as Int) })
        }
        let reasons = try db.read { db in
            try Row.fetchAll(db, sql: """
                SELECT reason, count(*) AS n FROM (
                  SELECT raw_source AS reason FROM metadata_value WHERE origin = 'unknown'
                  UNION ALL SELECT raw_source FROM resource_link WHERE origin = 'unknown'
                  UNION ALL SELECT raw_source FROM motion_link WHERE origin = 'unknown')
                GROUP BY 1 ORDER BY 2 DESC
                """)
        }
        report.unknownReasons = Dictionary(uniqueKeysWithValues: reasons.map { (($0["reason"] as String?) ?? "nil", $0["n"] as Int) })
        for table in ["track", "artist", "album", "playlist", "playlist_entry", "media_location", "metadata_value", "resource", "resource_link",
                      "motion_artwork", "motion_link", "playback_event", "enrichment_record", "audio_analysis", "motion_alignment", "background_job", "collection_order",
                      "collection_custom_position", "track_artist", "entity_external_id", "conversion_record", "ignore_rule"] {
            report.counts["rows.\(table)"] = try db.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table)") ?? 0 }
        }
    }

    // MARK: Per-field checks

    /// D7 priority: user > legacy > embedded > network > inferred.
    static let originRank = ["user": 0, "legacy": 1, "embedded": 2, "network": 3, "inferred": 4]

    /// The value the new library resolves for each display field must equal
    /// what v1 shows (its top-level sidecar value).
    private func verifyEffectiveValues(id: String, meta: LJ, problems: inout [String]) throws {
        let rows = try store.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT field, value, origin, selected_by, confidence FROM metadata_value WHERE entity_type = 'track' AND entity_id = ?", arguments: [id])
        }
        var best: [String: (rank: Int, confidence: Double, value: DatabaseValue)] = [:]
        for row in rows {
            let field: String = row["field"]
            let rank = (row["selected_by"] as String) == "user" ? 0 : Self.originRank[row["origin"], default: 9]
            let confidence = (row["confidence"] as Double?) ?? 0
            if best[field].map({ rank < $0.rank || (rank == $0.rank && confidence > $0.confidence) }) ?? true {
                best[field] = (rank, confidence, row["value"])
            }
        }
        // Fields v1 derives instead of storing (LibrarySidecars `project`):
        // tags, then the most confident suggestion.
        let override = meta["userMetadataOverride"]
        let manual = Self.protectedFields(override)
        let embedded = meta["embeddedMetadataSnapshot"]
        let suggestion = meta["enrichmentSuggestions"].array.max { ($0["confidence"].double ?? 0) < ($1["confidence"].double ?? 0) } ?? LJ(nil)
        let derived: [(String, LJ)] = [
            ("releaseYear", manual.contains("releaseYear") ? override["releaseYear"]
                : [override["releaseYear"], embedded["releaseYear"], suggestion["releaseYear"]].first { $0.exists } ?? LJ(nil)),
            ("compilation", [embedded["compilation"], suggestion["compilation"]].first { $0.exists } ?? LJ(nil)),
            ("musicBrainzReleaseID", manual.contains("musicBrainzReleaseID") ? meta["musicBrainzReleaseID"]
                : [meta["musicBrainzReleaseID"], embedded["musicBrainzReleaseID"], suggestion["musicBrainzReleaseID"]].first { $0.exists } ?? LJ(nil)),
        ]
        for (field, value) in derived {
            let expected = value.exists ? (value.databaseValue?.databaseValue ?? .null) : .null
            let actual = best[field]?.value ?? .null
            if actual != expected { problems.append("\(id): \(field) resolves to \(actual) instead of v1 \(expected)") }
        }
        for field in Self.trackTextFields + Self.trackNetworkFields {
            let shown = meta[field]
            guard shown.exists, shown.string != "" || field == "title" else { continue }
            let expected = shown.databaseValue?.databaseValue ?? .null
            guard let actual = best[field] else { problems.append("\(id): \(field) has no value"); continue }
            if actual.value != expected { problems.append("\(id): \(field) shows \(actual.value) instead of \(expected)") }
        }
    }

    /// Every v1 `preferenceStats` key against its column. Returns the number
    /// of fields compared. v1's two cached scores have no counterpart.
    private func verifyStats(id: String, meta: LJ, problems: inout [String]) throws -> Int {
        let stats = meta["preferenceStats"]
        let row = try store.pool.read { db in try Row.fetchOne(db, sql: "SELECT * FROM track_stats WHERE track_id = ?", arguments: [id]) }
        guard stats.exists else {
            if let plays = meta["playCount"].int {
                guard let row else { problems.append("\(id): stats missing for legacy playCount"); return 0 }
                if row["play_count"] != Int64(plays) { problems.append("\(id): play_count differs") }
                return 1
            }
            if row != nil { problems.append("\(id): stats row without v1 stats") }
            return 0
        }
        guard let row else { problems.append("\(id): stats missing"); return 0 }
        let mapped: Set<String> = ["playCount", "completePlayCount", "skipCount", "quickSkipCount", "totalPlayedSeconds", "lastPlayedAt",
                                   "lastCompletedAt", "lastSkippedAt", "manualLikeState", "preferenceScoreCache", "effectiveWeightCache"]
        for key in stats.keys where !mapped.contains(key) { problems.append("\(id): v1 stats key \(key) has no column") }
        func same(_ name: String, _ ok: Bool) { if !ok { problems.append("\(id): \(name) differs") } }
        same("play_count", row["play_count"] == Int64(stats["playCount"].int ?? 0))
        same("complete_play_count", row["complete_play_count"] == Int64(stats["completePlayCount"].int ?? 0))
        same("skip_count", row["skip_count"] == Int64(stats["skipCount"].int ?? 0))
        same("quick_skip_count", row["quick_skip_count"] == Int64(stats["quickSkipCount"].int ?? 0))
        same("total_played_ms", abs(Double(row["total_played_ms"] as Int64) - (stats["totalPlayedSeconds"].double ?? 0) * 1000) <= 1)
        for (column, key) in [("last_played_at", "lastPlayedAt"), ("last_completed_at", "lastCompletedAt"), ("last_skipped_at", "lastSkippedAt")] {
            let old = stats[key].string.flatMap { ISO8601DateFormatter().date(from: $0) }
            let new = (row[column] as Int64?).map { Date(timeIntervalSince1970: Double($0) / 1000) }
            same(column, old == nil ? new == nil : new.map { abs($0.timeIntervalSince(old!)) < 0.001 } == true)
        }
        same("like_state", row["like_state"] == (stats["manualLikeState"].string ?? "none"))
        return mapped.count
    }

    /// Every v1 history record against its event, field by field, in pages.
    private func verifyHistory(tracks: Set<String>) throws -> [String] {
        let source = legacy.appendingPathComponent("PlaybackHistory/PlaybackHistory.sqlite")
        guard FileManager.default.fileExists(atPath: source.path) else { return [] }
        let copy = target.appendingPathComponent("Staging/verify-history", isDirectory: true)
        try? FileManager.default.removeItem(at: copy)
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: copy) }
        for suffix in ["", "-wal", "-shm"] where FileManager.default.fileExists(atPath: source.path + suffix) {
            try FileManager.default.copyItem(atPath: source.path + suffix, toPath: copy.appendingPathComponent("PlaybackHistory.sqlite" + suffix).path)
        }
        let queue = try DatabaseQueue(path: copy.appendingPathComponent("PlaybackHistory.sqlite").path)
        func uuid(_ data: Data?) -> String? {
            guard let data, data.count == 16 else { return nil }
            return data.withUnsafeBytes { UUID(uuid: $0.load(as: uuid_t.self)) }.uuidString
        }
        var problems: [String] = []
        var lastPK: Int64 = -1
        var compared = 0
        var oldCount = 0
        while true {
            let rows = try queue.read { db in
                try Row.fetchAll(db, sql: "SELECT * FROM ZPLAYBACKHISTORYRECORD WHERE Z_PK > ? ORDER BY Z_PK LIMIT 1000", arguments: [lastPK])
            }
            guard let last = rows.last else { break }
            lastPK = last["Z_PK"]
            oldCount += rows.count
            try autoreleasepool {
                let ids = rows.compactMap { uuid($0["ZID"]) }
                let events = try store.pool.read { db in
                    try Row.fetchAll(db, sql: "SELECT * FROM playback_event WHERE event_uuid IN (\(ids.map { _ in "?" }.joined(separator: ",")))",
                                     arguments: StatementArguments(ids))
                }
                let byID = Dictionary(events.map { ($0["event_uuid"] as String, $0) }, uniquingKeysWith: { a, _ in a })
                for old in rows {
                    let known: Set<String> = ["Z_PK", "Z_ENT", "Z_OPT", "ZID", "ZTRACKID", "ZPLAYEDAT", "ZPLAYEDSECONDS", "ZDURATION", "ZTITLE", "ZARTIST", "ZALBUM"]
                    for column in old.columnNames where !known.contains(column) { problems.append("v1 history column \(column) has no mapping") }
                    guard let id = uuid(old["ZID"]) else { problems.append("Z_PK \(old["Z_PK"] as Int64): no ZID"); continue }
                    guard let new = byID[id] else { problems.append("\(id): event missing"); continue }
                    var diff: [String] = []
                    let playedAt = (old["ZPLAYEDAT"] as Double? ?? 0) + Date.timeIntervalBetween1970AndReferenceDate
                    if abs(Double(new["played_at"] as Int64) / 1000 - playedAt) > 0.001 { diff.append("played_at") }
                    func close(_ column: String, _ seconds: Double?) -> Bool {
                        guard let seconds else { return (new[column] as Int64?) == nil }
                        guard let ms = new[column] as Int64? else { return false }
                        return abs(Double(ms) - seconds * 1000) <= 1
                    }
                    if !close("played_ms", old["ZPLAYEDSECONDS"]) { diff.append("played_ms") }
                    if !close("duration_ms", old["ZDURATION"]) { diff.append("duration_ms") }
                    for (column, oldColumn) in [("title", "ZTITLE"), ("artist", "ZARTIST"), ("album", "ZALBUM")]
                        where (new[column] as String?) != (old[oldColumn] as String?) { diff.append(column) }
                    // Track IDs: kept when the track exists, NULL (snapshot only) when it was deleted.
                    let oldTrack = uuid(old["ZTRACKID"])
                    let expected = oldTrack.flatMap { tracks.contains($0) ? $0 : nil }
                    if (new["track_id"] as String?) != expected { diff.append("track_id") }
                    if !diff.isEmpty { problems.append("\(id): " + diff.joined(separator: ",")) }
                    compared += 1
                }
            }
        }
        let newCount = try store.pool.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM playback_event") ?? 0 }
        if newCount != oldCount { problems.append("events \(newCount) vs v1 records \(oldCount)") }
        report.counts["verify.historyRecordsCompared"] = compared
        return problems
    }

    /// D8: user choices only, every file present and intact.
    private func verifyGlobalStore() throws -> [String] {
        var problems: [String] = []
        let (images, motions, nonUser) = try global.pool.read { db in
            (try Row.fetchAll(db, sql: "SELECT hash, ext FROM resource WHERE storage = 'file'"),
             try Row.fetchAll(db, sql: "SELECT hash, ext FROM motion_artwork"),
             try Int.fetchOne(db, sql: """
                SELECT (SELECT count(*) FROM external_value WHERE selected_by != 'user')
                     + (SELECT count(*) FROM external_resource_link WHERE selected_by != 'user')
                     + (SELECT count(*) FROM external_motion_link WHERE selected_by != 'user')
                """) ?? 0)
        }
        if nonUser > 0 { problems.append("\(nonUser) automatic rows in the global store") }
        for row in images where !global.artwork.verify(hash: row["hash"], ext: row["ext"]) { problems.append("artwork \(row["hash"] as String)") }
        for row in motions where !global.motion.verify(hash: row["hash"], ext: row["ext"]) { problems.append("motion \(row["hash"] as String)") }
        let fk = try global.pool.read { db in try Row.fetchAll(db, sql: "PRAGMA foreign_key_check") }
        problems += fk.map { "fk \($0)" }
        for table in ["external_item", "external_value", "external_resource_link", "external_motion_link", "resource", "motion_artwork"] {
            report.counts["global.rows.\(table)"] = try global.pool.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table)") ?? 0 }
        }
        return problems
    }

    /// Every v1 sidecar key is either migrated or dropped on purpose;
    /// locations keep v1's source membership and NCM origin.
    private func verifyCoverage(id: String, meta: LJ, problems: inout [String]) throws {
        let topLevel: Set<String> = [
            "schemaVersion", "id", "title", "artist", "artistCredits", "album", "albumArtist", "description", "genreTags", "language",
            "labelOrCompany", "releaseDate", "qqMusicSongMid", "metadataSource", "metadataFetchedAt", "metadataConfidence",
            "musicBrainzReleaseID", "duration", "addedAt", "importedAt", "motionArtwork", "artworkIsUserSelected", "lyricsTimeOffsetMs",
            "originalFilePath", "artworkFileName", "lyricsFileName", "lyricsType", "ttmlLyricsFileName", "ncmSourcePath",
            "ncmSourceIdentity", "ncmConversionAssociation", "playCount", "preferenceStats", "mediaLocator", "availability",
            "embeddedMetadataSnapshot", "userMetadataOverride", "enrichmentSuggestions", "importProvenance", "audioProperties",
            // Managed mode: the file name under the track folder, the same as the locator's path.
            "audioFileName",
        ]
        for key in meta.keys where !topLevel.contains(key) { problems.append("\(id): sidecar key \(key) not migrated") }
        let ref = meta["mediaLocator"]["referenced"]
        let locator: Set<String> = ["fileBookmarkData", "fingerprint", "lastKnownPath", "ncmSourceIdentity", "primaryAudioProperties",
                                    "primaryLocationID", "primarySourceID", "sourceMemberships", "alternateLocations", "primaryContentDigest",
                                    "videoSource", "primaryAvailabilityRaw"]
        for key in ref.keys where !locator.contains(key) { problems.append("\(id): locator key \(key) not migrated") }
        for key in meta["mediaLocator"]["managed"].keys where key != "libraryRelativePath" { problems.append("\(id): managed locator key \(key) not migrated") }
        let alternate: Set<String> = ["id", "contentDigest", "fileBookmarkData", "fingerprint", "lastKnownPath", "sourceMemberships",
                                      "audioProperties", "ncmSourceIdentity", "videoSource", "availabilityRaw"]
        for location in ref["alternateLocations"].array {
            for key in location.keys where !alternate.contains(key) { problems.append("\(id): alternate key \(key) not migrated") }
        }
        try store.pool.read { db in
            if let membership = ref["sourceMemberships"].array.first(where: { $0["sourceID"].string == ref["primarySourceID"].string }) {
                let row = try Row.fetchOne(db, sql: """
                    SELECT source_id, relative_path FROM media_location
                    WHERE media_asset_id = (SELECT media_asset_id FROM track WHERE id = ?) AND is_primary = 1
                    """, arguments: [id])
                let source = membership["sourceID"].string, expected = membership["relativePath"].string
                let actualSource = row?["source_id"] as String?, actual = row?["relative_path"] as String?
                if actualSource != source || actual != expected {
                    // One difference is right: another song holds v1's path, and
                    // this one is unnamed or named by its own audio.
                    let taken = try Bool.fetchOne(db, sql: """
                        SELECT 1 FROM media_location WHERE source_id = ? AND relative_path = ?
                          AND media_asset_id != (SELECT media_asset_id FROM track WHERE id = ?)
                        """, arguments: [source, expected, id]) == true
                    let root = try String.fetchOne(db, sql: "SELECT last_known_path FROM source WHERE id = ?", arguments: [source]) ?? ""
                    let lastPath = ref["lastKnownPath"].string ?? meta["originalFilePath"].string
                    let own = root.isEmpty ? nil : lastPath.flatMap { Self.relative($0, under: root) }
                    if !taken || actualSource != source || (actual != nil && actual != own) {
                        problems.append("\(id): source membership differs")
                    }
                }
            }
            for identity in [ref["ncmSourceIdentity"], meta["ncmSourceIdentity"]] + ref["alternateLocations"].array.map({ $0["ncmSourceIdentity"] })
            where identity.exists {
                if try Int.fetchOne(db, sql: "SELECT count(*) FROM conversion_record WHERE source_identity = ?", arguments: [identity.jsonText]) == 0 {
                    problems.append("\(id): NCM origin lost")
                }
            }
            let suggestions = meta["enrichmentSuggestions"].array.count
            if suggestions > 0, try Int.fetchOne(db, sql: "SELECT count(*) FROM metadata_value WHERE entity_type = 'track' AND entity_id = ? AND origin = 'inferred'", arguments: [id]) == 0 {
                problems.append("\(id): enrichment suggestions lost")
            }
        }
    }

    /// design §14.5: managed audio per D5 (clone: size and file identity;
    /// copy: full-file hash), segments and shared programs.
    private func verifyMedia(id: String, meta: LJ, problems: inout [String]) throws {
        let locator = meta["mediaLocator"]
        let selection = Self.selection(meta)
        let segment = selection.exists ? LegacySegment(selection) : nil
        guard let row = try store.pool.read({ db in try Row.fetchOne(db, sql: """
            SELECT t.media_asset_id, t.segment_index, t.segment_start, t.segment_length, t.segment_timescale, a.kind AS asset_kind,
                   l.kind AS location_kind, l.managed_path, l.size, l.file_id, l.content_digest, l.availability
            FROM track t JOIN media_asset a ON a.id = t.media_asset_id
            LEFT JOIN media_location l ON l.media_asset_id = t.media_asset_id AND l.is_primary = 1
            WHERE t.id = ?
            """, arguments: [id]) }) else { problems.append("\(id): no track or asset"); return }
        if let segment {
            let actual = [row["segment_index"], row["segment_start"], row["segment_length"], row["segment_timescale"]] as [Int64?]
            if row["media_asset_id"] != programAsset(segment, meta: meta) || row["asset_kind"] != "program"
                || actual != [Int64(segment.trackNumber), segment.start, segment.length, segment.timeScale] {
                problems.append("\(id): segment differs")
            }
        } else if (row["segment_index"] as Int64?) != nil || row["asset_kind"] != "file" || row["media_asset_id"] != id {
            problems.append("\(id): whole-file track became a segment")
        }
        guard locator["kind"].string == "managed" else { return }
        guard row["location_kind"] == "managed", let path: String = row["managed_path"] else { problems.append("\(id): managed location missing"); return }
        let old = legacy.appendingPathComponent(locator["managed"]["libraryRelativePath"].string ?? "")
        guard FileManager.default.fileExists(atPath: old.path) else {
            // Already missing in v1: reported as an old-library anomaly, kept as missing.
            if row["availability"] != "missing" { problems.append("\(id): v1 file missing but location not marked missing") }
            return
        }
        let file = store.media.url(path)
        guard let size = try? ManagedMediaArea.size(of: file), size == (try? ManagedMediaArea.size(of: old)), size == (row["size"] as Int64) else {
            problems.append("\(id): managed file size differs"); return
        }
        if let digest: String = row["content_digest"] {
            // Copied: the whole file must hash as recorded.
            if HashFileArea.hashFile(file) != digest { problems.append("\(id): copied file hash differs") }
        } else {
            // Cloned: still the same file that was placed.
            var info = stat()
            if stat(file.path, &info) != 0 || Int64(bitPattern: UInt64(info.st_ino)) != (row["file_id"] as Int64?) {
                problems.append("\(id): cloned file identity differs")
            }
        }
    }

    static func columnDiff(_ a: TrackColumns, _ b: TrackColumns) -> String {
        Mirror(reflecting: a).children.compactMap { child -> String? in
            let other = Mirror(reflecting: b).children.first { $0.label == child.label }?.value
            let left = String(describing: child.value), right = String(describing: other ?? "nil")
            return left == right ? nil : "\(child.label ?? "?") \(left) → \(right)"
        }.joined(separator: ", ")
    }
}
