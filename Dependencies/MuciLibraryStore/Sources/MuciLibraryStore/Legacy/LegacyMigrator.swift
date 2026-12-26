import CryptoKit
import Foundation
import GRDB

/// v1 → v2 migration prototype (design §14, provenance-audit §3). Reads the
/// old library strictly read-only and writes a new library at `targetRoot`
/// (the `<name>.muci-migrating` directory). Stages are idempotent: each
/// stage commits a `stage.<name>` marker, the track stage also a cursor, so a
/// rerun on the same target resumes.
public final class LegacyMigrator {
    let legacy: URL
    let target: URL
    let batchSize: Int
    /// D8 global resource store; `externalOverrides` is the v1 UserDefaults
    /// `externalPlayback.matchOverrides.v1` exported as JSON (optional).
    let globalRoot: URL
    let externalOverrides: URL?
    var store: LibraryStore!
    var global: GlobalStore!
    public internal(set) var report = MigrationReport()

    // Lookups shared between stages; rebuilt from the new DB on resume.
    var bindings: [(id: String, playlistID: String, sourceID: String, json: LJ)] = []
    private var usedPaths: Set<String> = []
    /// Program assets (CUE / SACD) already written: later segments only add their track.
    var sharedAssets: Set<String> = []
    /// By v1 program group: its files and each file's lowest segment
    /// number, collected with `albumGroups`.
    var programFiles: [String: [String: Int]] = [:]
    /// v1 album grouping of the old library (D9), computed once per run.
    var albumGroups: [LegacyGrouping.Group]?

    /// Cancels before the next song; what is committed stays.
    let control: MigrationControl?
    let progress: (@Sendable (MigrationProgress) -> Void)?

    public init(legacyRoot: URL, targetRoot: URL, globalRoot: URL? = nil, externalOverrides: URL? = nil, batchSize: Int = 200,
                control: MigrationControl? = nil, progress: (@Sendable (MigrationProgress) -> Void)? = nil) {
        self.control = control
        self.progress = progress
        legacy = legacyRoot.standardizedFileURL
        target = targetRoot.standardizedFileURL
        self.globalRoot = (globalRoot ?? target.deletingLastPathComponent().appendingPathComponent("Global")).standardizedFileURL
        self.externalOverrides = externalOverrides
        self.batchSize = batchSize
        report.legacyRoot = legacy.path
        report.targetRoot = target.path
    }

    public func run() throws -> MigrationReport {
        let started = Date()
        // §14.4: an old App must not write the library while it is read.
        // Holding its lock writes nothing; it is dropped when run returns.
        let legacyLock: LibraryLease?
        do { legacyLock = try LibraryLease.holdLegacy(libraryRoot: legacy) } catch LibraryLeaseError.inUse {
            throw MigrationError.legacyInUse
        }
        defer { legacyLock?.release() }
        let library = try LJ.load(legacy.appendingPathComponent("library.json"))
        guard library["schemaVersion"].int == 1 else { throw MigrationError.incompatible("library.json schema \(library["schemaVersion"].int ?? -1)") }
        guard let mode = library["mode"].string, mode == "referenced" || mode == "managed" else {
            throw MigrationError.incompatible("mode \(library["mode"].string ?? "nil")")
        }
        guard let libraryID = library["libraryID"].string else { throw MigrationError.incompatible("no libraryID") }
        let open = { [target] in
            try LibraryStore.createMigrating(
                at: target, id: libraryID, name: library["displayName"].string ?? "Library", mode: mode,
                migratedFrom: "v1:\(libraryID)", createdAt: library["createdAt"].isoMs)
        }
        defer { closeStores() }
        store = try open()
        global = try GlobalStore(rootURL: globalRoot)

        // Resume: counts and anomalies of committed work come back with it.
        if let saved = try store.pool.read({ db in try String.fetchOne(db, sql: "SELECT value FROM migration_state WHERE key = 'report'") }),
           let restored = try? JSONDecoder().decode(MigrationReport.self, from: Data(saved.utf8)) {
            report = restored
            report.stageSeconds = [:]
            report.checks = [:]
            report.failures = []
            report.trackBatchFootprintMB = []
        }
        // §14.4: the old library may have changed while the migration was paused.
        if let reason = try prepareResume() {
            try restartTarget(reason: reason, create: open)
        }
        try stage("manifest", recordManifest)
        try stage("library", migrateLibraryAndSources)
        try stage("artists", migrateArtists)
        try stage("albums", migrateAlbums)
        try stage("tracks", migrateTracks)
        try stage("reprocess", reprocessTracks)
        try stage("segments", migrateSegmentState)
        try stage("albumTrackNumbers", migrateAlbumTrackNumbers)
        try stage("albumMotion", migrateAlbumMotion)
        // v1 flags claim files that could not be read and motion inherited
        // from the album; v2 flags follow the track's own links.
        try stage("resourceFlags") { try self.store.pool.write { db in try LibraryStore.syncResourceFlags(db, trackID: nil) } }
        try stage("playlists", migratePlaylists)
        try stage("ordering", migrateOrdering)
        try stage("enrichment", migrateEnrichmentRecords)
        try stage("external", migrateExternalPlayback)
        try stage("conversions", migrateConversions)
        try stage("history", migrateHistory)
        try stage("analysis", migrateAnalysis)
        try stage("retention", accountRetention)
        try store.pool.write { db in
            try db.execute(sql: "UPDATE library SET change_seq = 1")
        }
        let verifyStart = Date()
        try verify()
        report.stageSeconds["verify"] = Date().timeIntervalSince(verifyStart)
        report.stageFootprintMB["verify"] = Footprint.megabytes(Footprint.current())
        report.totalSeconds = Date().timeIntervalSince(started)
        report.peakFootprintMB = max(report.peakFootprintMB, Footprint.megabytes(Footprint.current()))
        let data = try JSONEncoder.pretty.encode(report)
        try data.write(to: target.appendingPathComponent("migration-report.json"))
        // §14.6 may only enable a verified migration.
        let phase = report.failures.isEmpty ? "verified" : "failed"
        _ = try store.durableWrite { db in
            try db.execute(sql: "INSERT OR REPLACE INTO migration_state (key, value) VALUES ('phase', ?)", arguments: [phase])
        }
        return report
    }

    // MARK: Stage plumbing

    func stage(_ name: String, _ body: () throws -> Void) throws {
        let done = try store.pool.read { db in
            try String.fetchOne(db, sql: "SELECT value FROM migration_state WHERE key = ?", arguments: ["stage.\(name)"])
        }
        if done == "done" { return }
        try checkCancelled()
        progress?(MigrationProgress(stage: name, done: 0, total: 0))
        let start = Date()
        try body()
        let saved = savedReport()
        try store.pool.write { db in
            try db.execute(sql: "INSERT OR REPLACE INTO migration_state (key, value) VALUES (?, 'done')", arguments: ["stage.\(name)"])
            try db.execute(sql: "INSERT OR REPLACE INTO migration_state (key, value) VALUES ('report', ?)", arguments: [saved])
            // The report as of the first full track pass: a later resume
            // that re-processes tracks starts its report again from here.
            if name == "tracks" {
                try db.execute(sql: "INSERT OR REPLACE INTO migration_state (key, value) VALUES ('report.afterTracks', ?)", arguments: [saved])
            }
        }
        report.stageSeconds[name] = Date().timeIntervalSince(start)
        let footprint = Footprint.megabytes(Footprint.current())
        report.stageFootprintMB[name] = footprint
        report.peakFootprintMB = max(report.peakFootprintMB, footprint)
    }

    func url(_ relative: String) -> URL { legacy.appendingPathComponent(relative) }

    func legacyRelative(_ file: URL) -> String {
        let path = file.standardizedFileURL.path
        return path.hasPrefix(legacy.path + "/") ? String(path.dropFirst(legacy.path.count + 1)) : path
    }

    /// Report state committed with each transaction, so a resumed run
    /// reports the whole migration and not only its own part.
    func savedReport() -> String {
        String(decoding: (try? JSONEncoder().encode(report)) ?? Data("{}".utf8), as: UTF8.self)
    }

    /// Lists names only. `contentsOfDirectory(at:)` costs about 10 KB of
    /// autoreleased objects per entry (49 MB for 5,000 track folders,
    /// measured), so the listing is by path inside its own pool.
    func children(_ relative: String) -> [URL] {
        let base = url(relative)
        let names = autoreleasepool { (try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? [] }
        return names.filter { !$0.hasPrefix(".") }.sorted().map { base.appendingPathComponent($0) }
    }

    func isDirectory(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
    }

    func load(_ file: URL, kind: String) -> LJ? {
        // Optional files that v1 never created are not anomalies.
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        do { return try LJ.load(file) } catch {
            report.anomaly("\(kind).unreadable", file.path.replacingOccurrences(of: legacy.path + "/", with: ""))
            return nil
        }
    }

    func count(_ key: String, _ delta: Int = 1) { report.counts[key, default: 0] += delta }

    // MARK: Manifest (design §14.4: stat only, no reads)

    func recordManifest() throws {
        let entries = Self.statTree(legacy)
        try store.pool.write { db in
            try db.execute(sql: "DELETE FROM migration_source_item")
            for entry in entries {
                try db.execute(sql: "INSERT OR REPLACE INTO migration_source_item (relative_path, size, mtime_ns, file_id) VALUES (?, ?, ?, ?)",
                               arguments: [entry.path, entry.size, entry.mtimeNs, entry.fileID])
            }
        }
        count("manifest.files", entries.count)
    }

    struct StatEntry: Equatable { var path: String; var size: Int64; var mtimeNs: Int64; var fileID: Int64 }

    static func statTree(_ root: URL) -> [StatEntry] {
        // Relative paths come from the enumerator itself: trimming the
        // root's path breaks when the root is reached through a symlink
        // (`/var` → `/private/var`).
        // The enumerator autoreleases every path; drained per entry.
        guard let walker = FileManager.default.enumerator(atPath: root.path) else { return [] }
        let base = root.path
        var result: [StatEntry] = []
        while let entry = autoreleasepool(invoking: { () -> StatEntry?? in
            guard let path = walker.nextObject() as? String else { return nil }
            // SQLite side files of the history store change whenever any
            // reader maps them; they are compared through the main file.
            if path.hasSuffix("-shm") || path.hasSuffix(".lock") { return .some(nil) }
            var info = stat()
            guard lstat(base + "/" + path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return .some(nil) }
            var owned = path
            owned.makeContiguousUTF8()
            return StatEntry(
                path: owned, size: Int64(info.st_size),
                mtimeNs: Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec),
                fileID: Int64(bitPattern: UInt64(info.st_ino))
            )
        }) {
            if let entry { result.append(entry) }
        }
        return result
    }

    // MARK: Library, settings, sources, ignore rules

    func migrateLibraryAndSources() throws {
        var ops = Ops()
        if let settings = load(url("Settings/library-settings.json"), kind: "settings") {
            for key in settings.keys where key != "schemaVersion" {
                let value = settings[key]
                ops.add("INSERT OR REPLACE INTO library_setting (key, value) VALUES (?, ?)",
                        [key, key.hasSuffix("BookmarkData") ? value.base64 : value.databaseValue])
            }
        }
        for dir in children("Sources") where isDirectory(dir) {
            guard let source = load(dir.appendingPathComponent("source.json"), kind: "source"),
                  let id = source["id"].string else { continue }
            ops.add("""
                INSERT INTO source (id, kind, display_name, root_bookmark, last_known_path, monitor_policy, status,
                                    last_reconciled_at, updated_seq, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, 1, ?)
                """, [id, source["mode"].string == "file" ? "file" : "directory", source["displayName"].string ?? "",
                      source["rootBookmarkData"].base64, source["lastKnownPath"].string,
                      source["monitorPolicy"].string ?? "on", source["status"].string ?? "available",
                      source["lastScan"].isoMs, source["createdAt"].isoMs])
            for path in source["excludedRelativePaths"].strings {
                ops.add("INSERT OR IGNORE INTO source_excluded_path (source_id, relative_path) VALUES (?, ?)", [id, path])
            }
            count("sources")
        }
        if let ignored = load(url("Sources/ignored-items.json"), kind: "ignored") {
            for item in ignored["items"].array {
                let identity = LegacyFileIdentity(item["fingerprint"]["identity"])
                ops.add("""
                    INSERT OR IGNORE INTO ignore_rule (id, volume_uuid, file_id, last_known_path, reason, created_at)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """, [item["id"].string ?? UUID().uuidString, identity.volumeUUID, identity.fileID,
                          item["lastKnownPath"].string, item["reason"].string, item["createdAt"].isoMs])
                count("ignoreRules")
            }
        }
        try store.pool.write { db in try ops.apply(db) }
    }

    func loadBindings() {
        bindings = []
        for dir in children("Sources") where isDirectory(dir) {
            guard let source = load(dir.appendingPathComponent("source.json"), kind: "source"),
                  let sourceID = source["id"].string else { continue }
            for binding in source["playlistBindings"].array {
                guard let id = binding["id"].string, let playlistID = binding["playlistID"].string else { continue }
                bindings.append((id, playlistID, sourceID, binding))
            }
        }
    }

    // MARK: Entity metadata (artists, albums)

    /// Writes one `metadata_value` row per field with the provenance rule of
    /// provenance-audit §3 for entity sidecars.
    func entityMetadata(_ ops: inout Ops, type: String, id: String, meta: LJ, fields: [String], manual: Set<String>) {
        let source = meta["metadataSource"].nonEmpty
        let fetchedAt = meta["metadataFetchedAt"].isoMs
        let confidence = meta["metadataConfidence"].double
        for field in fields {
            let value = meta[field]
            if manual.contains(field) {
                putMetadata(&ops, type: type, id: id, field: field, value: value.databaseValue, .user(at: nil, raw: "manuallyEditedFields"))
                continue
            }
            guard value.exists else { continue }
            // D7: the value shown today, plus its source row when v1 recorded one.
            putMetadata(&ops, type: type, id: id, field: field, value: value.databaseValue,
                        .legacy(provider: source, raw: source.map { "metadataSource:\($0)" } ?? "v1.sidecar;noMetadataSource", at: fetchedAt))
            if let source {
                let isBookkeeping = field.hasPrefix("metadata")
                putMetadata(&ops, type: type, id: id, field: field, value: value.databaseValue,
                            Provenance(origin: "network", selectedBy: "auto", provider: source, confidence: isBookkeeping ? nil : confidence,
                                       recordedAt: fetchedAt, rawSource: isBookkeeping ? field : "metadataSource:\(source)"))
            }
        }
    }

    func putMetadata(_ ops: inout Ops, type: String, id: String, field: String, value: DBValue, _ p: Provenance) {
        ops.add("INSERT OR REPLACE INTO metadata_value (entity_type, entity_id, field, value, \(Provenance.columns)) VALUES (?, ?, ?, ?, \(Provenance.placeholders))",
                [type, id, field, value] + p.values)
    }

    func putResourceLink(_ ops: inout Ops, ownerType: String, ownerID: String, role: String, hash: String?, format: String?, _ p: Provenance) {
        ops.add("INSERT OR REPLACE INTO resource_link (owner_type, owner_id, role, resource_hash, format, \(Provenance.columns)) VALUES (?, ?, ?, ?, ?, \(Provenance.placeholders))",
                [ownerType, ownerID, role, hash, format] + p.values)
    }

    /// Clones an image into `Artwork/` and adds its `resource` row.
    func storeImage(_ ops: inout Ops, _ file: URL) -> String? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let ext = file.pathExtension.lowercased().isEmpty ? "img" : file.pathExtension.lowercased()
        do {
            let stored = try store.artwork.storeFile(at: file, ext: ext)
            switch stored.cloned {
            case true?: report.files.artworkCloned += 1
            case false?: report.files.artworkCopied += 1
            case nil: report.files.artworkDeduped += 1
            }
            let size = ImageProbe.size(of: file)
            ops.add("INSERT OR IGNORE INTO resource (hash, kind, storage, ext, mime, byte_size, original_file_name, width, height) VALUES (?, 'image', 'file', ?, ?, ?, ?, ?, ?)",
                    [stored.hash, ext, ImageProbe.mime(ext: ext), stored.byteSize, file.lastPathComponent, size?.0, size?.1])
            return stored.hash
        } catch {
            report.anomaly("artwork.unreadable", file.path)
            return nil
        }
    }

    /// Lyrics go inline into `resource_data` (design §6).
    func storeLyrics(_ ops: inout Ops, _ file: URL, ext: String) -> (hash: String, textHash: String)? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        let hash = HashFileArea.sha256(data)
        ops.add("INSERT OR IGNORE INTO resource (hash, kind, storage, ext, byte_size, original_file_name) VALUES (?, 'lyrics', 'inline', ?, ?, ?)",
                [hash, ext, data.count, file.lastPathComponent])
        ops.add("INSERT OR IGNORE INTO resource_data (hash, data) VALUES (?, ?)", [hash, data])
        return (hash, Self.textHash(String(decoding: data, as: UTF8.self)))
    }

    static func textHash(_ text: String) -> String {
        HashFileArea.sha256(Data(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8))
    }

    /// The sort choice that shows a list as v1 did. v1 reads a top-level
    /// list's missing direction as descending; a sidecar choice without a
    /// direction is no choice (`validSortPreference`). The All pages ignored
    /// the direction for a custom order, and for play and preference totals,
    /// which albums and playlists always ran high to low.
    static func sortChoice(scope: String, json: LJ) -> (key: String, order: String)? {
        guard let key = json["trackSortKey"].string ?? json["sortKey"].string else { return nil }
        if scope.hasPrefix("all"), key == "custom" { return (key, "ascending") }
        if ["allAlbums", "allPlaylists"].contains(scope), ["playCountTotal", "preferenceTotal"].contains(key) { return (key, "descending") }
        return (json["trackSortOrder"].string ?? json["sortOrder"].string ?? (scope.hasPrefix("all") ? "descending" : nil)).map { (key, $0) }
    }

    /// v1 showed a custom order as saved in both directions, with new songs
    /// on top when descending; here descending shows the last position
    /// first, so such an order is stored turned around.
    static func isCustomReversed(_ choice: (key: String, order: String)?) -> Bool {
        choice?.key == "custom" && choice?.order == "descending"
    }

    func sortOrder(_ ops: inout Ops, scope: String, id: String, json: LJ, customKey: String?) {
        let choice = Self.sortChoice(scope: scope, json: json)
        if let choice {
            ops.add("INSERT OR REPLACE INTO collection_order (scope_type, scope_id, sort_key, sort_order) VALUES (?, ?, ?, ?)",
                    [scope, id, choice.key, choice.order])
        }
        guard let customKey else { return }
        let items = json[customKey].strings
        for (position, item) in (Self.isCustomReversed(choice) ? items.reversed() : items).enumerated() {
            ops.add("INSERT OR REPLACE INTO collection_custom_position (scope_type, scope_id, item_id, position) VALUES (?, ?, ?, ?)",
                    [scope, id, item, position])
        }
    }

    // MARK: Artists and albums

    func migrateArtists() throws {
        var ops = Ops()
        var names: Set<String> = []
        for dir in children("Artists") where isDirectory(dir) {
            guard let meta = load(dir.appendingPathComponent("meta.json"), kind: "artist") else { continue }
            let id = meta["id"].string ?? dir.lastPathComponent
            let canonical = meta["canonicalName"].string ?? LegacyText.sortKey(meta["displayName"].string)
            var disambiguation = ""
            if !names.insert(canonical).inserted {
                disambiguation = id
                report.anomaly("artist.duplicateCanonicalName", "\(canonical) → kept apart by id")
            }
            ops.add("""
                INSERT INTO artist (id, canonical_name, disambiguation, display_name, sort_name, updated_seq, created_at, updated_at)
                VALUES (?, ?, ?, ?, ?, 1, ?, ?)
                ON CONFLICT(id) DO UPDATE SET canonical_name = excluded.canonical_name, disambiguation = excluded.disambiguation,
                  display_name = excluded.display_name, sort_name = excluded.sort_name, created_at = excluded.created_at,
                  updated_at = excluded.updated_at
                """,
                    [id, canonical, disambiguation, meta["displayName"].string ?? canonical,
                     store.collation.key(meta["displayName"].string ?? canonical), meta["createdAt"].isoMs,
                     Self.entryUpdatedAt(meta)])
            let manual = Set(meta["manuallyEditedFields"].strings)
            entityMetadata(&ops, type: "artist", id: id, meta: meta, fields: Self.artistMetadataFields, manual: manual)
            if let mid = meta["qqMusicSingerMid"].nonEmpty {
                ops.add("INSERT OR REPLACE INTO entity_external_id (owner_type, owner_id, provider, value) VALUES ('artist', ?, 'qqmusic', ?)", [id, mid])
            }
            if let name = meta["artworkFileName"].string, let hash = storeImage(&ops, dir.appendingPathComponent(name)) {
                putResourceLink(&ops, ownerType: "artist", ownerID: id, role: "artwork", hash: hash, format: nil,
                                manual.contains("artwork") ? .user(at: nil, raw: "manuallyEditedFields:artwork") : .unknown(raw: "artist.artworkFileName"))
            }
            sortOrder(&ops, scope: "artist", id: id, json: meta, customKey: "customTrackOrder")
            count("artists")
        }
        try store.pool.write { db in try ops.apply(db) }
    }

    /// Sidecar fields of v1 `ArtistEntry` / `AlbumEntry` kept as metadata rows.
    static let artistMetadataFields = ["description", "genreTags", "region", "foreignName",
                                       "metadataSource", "metadataFetchedAt", "metadataConfidence"]
    static let albumMetadataFields = ["description", "albumType", "genreTags", "language", "labelOrCompany", "releaseDate", "releaseYear",
                                      "metadataSource", "metadataFetchedAt", "metadataConfidence"]

    /// v1 sidecars decode a missing `updatedAt` as `createdAt`.
    static func entryUpdatedAt(_ meta: LJ) -> Int64? {
        meta["updatedAt"].isoMs ?? meta["createdAt"].isoMs
    }

    func migrateAlbums() throws {
        var ops = Ops()
        // v1 shows and sorts an album by its runtime group's artist name
        // (LibraryMetadataSync), then the sidecar's, then the artist's.
        let artistNames = try store.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT canonical_name, display_name FROM artist")
                .reduce(into: [String: String]()) { $0[$1["canonical_name"]] = $0[$1["canonical_name"]] ?? $1["display_name"] }
        }
        let groupArtists = Dictionary(legacyAlbumGroups().map { ($0.key, $0.artistDisplayName) }, uniquingKeysWith: { a, _ in a })
        var keys: Set<String> = []
        for dir in children("Albums") where isDirectory(dir) {
            guard let meta = load(dir.appendingPathComponent("meta.json"), kind: "album") else { continue }
            let id = meta["id"].string ?? dir.lastPathComponent
            var key = meta["canonicalKey"].string ?? id
            if !keys.insert(key).inserted {
                report.anomaly("album.duplicateCanonicalKey", key)
                key += "•dup:\(id)"
            }
            let artistCanonical = meta["primaryArtistCanonicalName"].string ?? ""
            let artist = groupArtists[key] ?? meta["primaryArtistDisplayName"].nonEmpty ?? artistNames[artistCanonical] ?? artistCanonical
            ops.add("""
                INSERT INTO album (id, canonical_key, display_title, artist_display, primary_artist_canonical_name, title_sort, artist_sort,
                                   year, loudness_unified, updated_seq, created_at, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?)
                ON CONFLICT(id) DO UPDATE SET canonical_key = excluded.canonical_key, display_title = excluded.display_title,
                  artist_display = excluded.artist_display,
                  primary_artist_canonical_name = excluded.primary_artist_canonical_name, title_sort = excluded.title_sort,
                  artist_sort = excluded.artist_sort, year = excluded.year, loudness_unified = excluded.loudness_unified,
                  created_at = excluded.created_at, updated_at = excluded.updated_at
                """, [id, key, meta["displayTitle"].string ?? "", artist, artistCanonical,
                      store.collation.key(meta["displayTitle"].string ?? ""), store.collation.key(artist),
                      meta["year"].int ?? meta["releaseYear"].int, meta["loudnessUnified"].bool, meta["createdAt"].isoMs,
                      Self.entryUpdatedAt(meta)])
            let manual = Set(meta["manuallyEditedFields"].strings)
            entityMetadata(&ops, type: "album", id: id, meta: meta, fields: Self.albumMetadataFields, manual: manual)
            if let mid = meta["qqMusicAlbumMid"].nonEmpty {
                ops.add("INSERT OR REPLACE INTO entity_external_id (owner_type, owner_id, provider, value) VALUES ('album', ?, 'qqmusic', ?)", [id, mid])
            }
            if let name = meta["artworkFileName"].string, let hash = storeImage(&ops, dir.appendingPathComponent(name)) {
                putResourceLink(&ops, ownerType: "album", ownerID: id, role: "artwork", hash: hash, format: nil,
                                manual.contains("artwork") ? .user(at: nil, raw: "manuallyEditedFields:artwork") : .unknown(raw: "album.artworkFileName"))
            }
            sortOrder(&ops, scope: "album", id: id, json: meta, customKey: "customTrackOrder")
            count("albums")
        }
        try runtimeAlbumOps(&ops, sidecarKeys: keys)
        try store.pool.write { db in try ops.apply(db) }
    }

    // MARK: Tracks

    /// Compact per-track view of the enrichment records: hashes and URLs
    /// only, so a 20K library does not hold every payload in memory.
    struct TrackEnrichment {
        var updatedAt: Int64?
        var lyrics: [(textHash: String, provider: String, songID: String?)] = []
        var motionProvider: [String: (provider: String, matchKind: String?, songID: String?)] = [:]
        var manualMotion: (source: String, urls: [String], albumID: String?)?
        var albumMotionIdentity: String?
        /// v1 `motionAlbumIdentity` catalog: query.appleAlbumID, else the first Apple result's album.
        var appleAlbumID: String?
    }

    func loadTrackEnrichment() -> [String: TrackEnrichment] {
        var result: [String: TrackEnrichment] = [:]
        for file in children("Enrichment/Records") where file.pathExtension == "json" {
            autoreleasepool {
                guard let record = load(file, kind: "enrichment"),
                      let key = record["query"]["key"].string, key.hasPrefix("track:") else { return }
                var entry = TrackEnrichment(updatedAt: record["updatedAt"].isoMs, albumMotionIdentity: record["albumMotionIdentity"].string)
                for item in record["results"].array {
                    let provider = item["source"].string ?? ""
                    if let ttml = item["lyricsTTML"].nonEmpty {
                        entry.lyrics.append((Self.textHash(ttml), provider, item["songID"].string))
                    }
                    for motion in item["motion"].array {
                        if let url = motion["url"].string {
                            entry.motionProvider[url] = (provider, item["matchKind"].string, item["songID"].string)
                        }
                    }
                }
                entry.appleAlbumID = record["query"]["appleAlbumID"].nonEmpty
                    ?? record["results"].array.first { ["appleWeb", "appleCache"].contains($0["source"].string ?? "") }?["albumID"].nonEmpty
                let manual = record["manualMotionSelection"]
                if manual.exists {
                    entry.manualMotion = (manual["source"].string ?? "manual",
                                          manual["motion"].array.compactMap { $0["url"].string },
                                          manual["albumID"].string)
                }
                result[String(key.dropFirst("track:".count)).uppercased()] = entry
            }
        }
        return result
    }

    /// Lookups the track stage needs from earlier stages (valid on resume).
    struct TrackContext {
        var sourcePaths: [String: String]
        var knownArtists: [String: String]
        /// D9: the album v1 grouping puts each track in.
        var albumByTrack: [String: String] = [:]
        var enrichment: [String: TrackEnrichment]
    }

    func trackContext() throws -> TrackContext {
        let (sourcePaths, artistIDs, albums) = try store.pool.read { db in
            let sources = try Row.fetchAll(db, sql: "SELECT id, last_known_path FROM source")
                .reduce(into: [String: String]()) { $0[$1["id"]] = $1["last_known_path"] ?? "" }
            let artists = try Row.fetchAll(db, sql: "SELECT canonical_name, id FROM artist WHERE disambiguation = '' OR disambiguation = id")
                .reduce(into: [String: String]()) { $0[$1["canonical_name"]] = $0[$1["canonical_name"]] ?? $1["id"] }
            let albums = try Row.fetchAll(db, sql: "SELECT canonical_key, id FROM album")
                .reduce(into: [String: String]()) { $0[$1["canonical_key"]] = $1["id"] }
            return (sources, artists, albums)
        }
        var context = TrackContext(sourcePaths: sourcePaths, knownArtists: artistIDs, enrichment: loadTrackEnrichment())
        for group in legacyAlbumGroups() {
            guard let album = albums[group.key] else { continue }
            for track in group.trackIDs { context.albumByTrack[track] = album }
        }
        usedPaths = try store.pool.read { db in
            Set(try Row.fetchAll(db, sql: "SELECT source_id, relative_path FROM media_location WHERE source_id IS NOT NULL AND relative_path IS NOT NULL")
                .map { "\($0["source_id"] as String)/\($0["relative_path"] as String)" })
        }
        sharedAssets = Set(try store.pool.read { db in try String.fetchAll(db, sql: "SELECT id FROM media_asset WHERE kind = 'program'") })
        return context
    }

    /// Writes the given track folders in batches; `extra` rides with each
    /// batch's transaction (cursor, report).
    /// `before`: songs an earlier run already wrote.
    func writeTracks(_ dirs: [URL], before: Int, context: inout TrackContext, extra: (ArraySlice<URL>) -> [(String, [DBValue])]) throws {
        for batch in stride(from: 0, to: dirs.count, by: batchSize).map({ dirs[$0..<min($0 + batchSize, dirs.count)] }) {
            var ops = Ops()
            for (index, dir) in zip(batch.indices, batch) {
                try checkCancelled()
                progress?(MigrationProgress(stage: "tracks", done: before + index, total: before + dirs.count))
                try autoreleasepool {
                    try trackOps(&ops, dir: dir, sourcePaths: context.sourcePaths, knownArtists: &context.knownArtists,
                                 albumByTrack: context.albumByTrack, enrichment: context.enrichment)
                }
            }
            for (sql, arguments) in extra(batch) { ops.add(sql, arguments) }
            ops.add("INSERT OR REPLACE INTO migration_state (key, value) VALUES ('report', ?)", [savedReport()])
            try store.pool.write { db in try ops.apply(db) }
            let footprint = Footprint.megabytes(Footprint.current())
            report.trackBatchFootprintMB.append((footprint * 10).rounded() / 10)
            report.peakFootprintMB = max(report.peakFootprintMB, footprint)
            progress?(MigrationProgress(stage: "tracks", done: before + batch.endIndex, total: before + dirs.count))
        }
    }

    func migrateTracks() throws {
        var context = try trackContext()
        let cursor = try store.pool.read { db in
            try String.fetchOne(db, sql: "SELECT value FROM migration_state WHERE key = 'tracks.cursor'")
        }
        let all = children("Tracks")
        let dirs = all.filter { cursor == nil || $0.lastPathComponent > cursor! }
        try writeTracks(dirs, before: all.count - dirs.count, context: &context) { batch in
            [("INSERT OR REPLACE INTO migration_state (key, value) VALUES ('tracks.cursor', ?)", [batch.last!.lastPathComponent])]
        }
    }

    func trackOps(_ ops: inout Ops, dir: URL, sourcePaths: [String: String], knownArtists: inout [String: String],
                          albumByTrack: [String: String], enrichment: [String: TrackEnrichment]) throws {
        guard let meta = load(dir.appendingPathComponent("meta.json"), kind: "track") else { return }
        let id = dir.lastPathComponent
        if meta["id"].string != id { report.anomaly("track.idMismatch", id) }
        let locator = meta["mediaLocator"]
        let kind = locator["kind"].string
        guard kind == "referenced" || kind == "managed" else {
            report.anomaly("track.unsupportedLocator", "\(id): \(kind ?? "nil")")
            return
        }
        let ref = locator["referenced"]
        let fingerprint = ref["fingerprint"]
        let identity = LegacyFileIdentity(fingerprint["identity"])
        let lastPath = ref["lastKnownPath"].string ?? meta["originalFilePath"].string
        let audio = meta["audioProperties"].exists ? meta["audioProperties"] : ref["primaryAudioProperties"]
        let selectionJSON = Self.selection(meta)
        let segment = selectionJSON.exists ? LegacySegment(selectionJSON) : nil
        if selectionJSON.exists && segment == nil { report.anomaly("track.badSegment", id) }
        // One asset per physical file. A CUE / SACD program is shared by its
        // segment tracks (design §6 shared media, audit E5).
        let assetID = segment.map { programAsset($0, meta: meta) } ?? id
        let firstUse = segment == nil || sharedAssets.insert(assetID).inserted
        let fileName = kind == "managed"
            ? URL(fileURLWithPath: locator["managed"]["libraryRelativePath"].string ?? "").lastPathComponent
            : lastPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? ""
        var availability = meta["availability"].string ?? "available"

        if firstUse, kind == "managed" {
            availability = try managedMediaOps(&ops, id: id, assetID: assetID, locator: locator, segment: segment, audio: audio)
        } else if firstUse {
            ops.add("""
                INSERT INTO media_asset (id, kind, original_file_name, format, codec, bitrate, sample_rate, bit_depth, channels,
                                         decoded_sample_rate, is_lossless, byte_size, content_digest)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [assetID, segment == nil ? "file" : "program", fileName, audio["format"].string, audio["codec"].string,
                      audio["bitrateKbps"].int, audio["sampleRateHz"].double, audio["bitDepth"].int, audio["channelCount"].int,
                      audio["decodedSampleRateHz"].double, audio["isLossless"].bool, fingerprint["fileSize"].int ?? 0,
                      ref["primaryContentDigest"].string])
            var sourceID = ref["primarySourceID"].string
            if let candidate = sourceID, sourcePaths[candidate] == nil {
                report.anomaly("location.unknownSource", "\(id) → \(candidate)")
                sourceID = nil
            }
            var relative: String?
            // v1 records the source membership (source + relative path) itself;
            // the path under the source root is the fallback.
            if let membership = ref["sourceMemberships"].array.first(where: { $0["sourceID"].string == sourceID }) {
                relative = membership["relativePath"].string
            } else if let sourceID, let root = sourcePaths[sourceID], let lastPath {
                relative = Self.relative(lastPath, under: root)
            }
            if ref["sourceMemberships"].array.count > 1 { report.anomaly("location.multipleMemberships", id) }
            if let sourceID, let path = relative, !usedPaths.insert("\(sourceID)/\(path)").inserted {
                report.anomaly("location.duplicatePath", "\(id): \(path)")
                // Two songs converted from one original both name it: the
                // later one is named by its own audio, when that is free.
                let root = sourcePaths[sourceID] ?? ""
                let own = root.isEmpty ? nil : lastPath.flatMap { Self.relative($0, under: root) }
                relative = own.flatMap { usedPaths.insert("\(sourceID)/\($0)").inserted ? $0 : nil }
            }
            ops.add("""
                INSERT INTO media_location (id, media_asset_id, kind, source_id, relative_path, file_bookmark, last_known_path, is_primary,
                                            availability, volume_uuid, file_id, size, mtime_ns, content_digest, video_source)
                VALUES (?, ?, 'referenced', ?, ?, ?, ?, 1, ?, ?, ?, ?, ?, ?, ?)
                """, [ref["primaryLocationID"].string ?? derivedID("v1-location:\(assetID)"), assetID, sourceID, relative,
                      ref["fileBookmarkData"].base64, lastPath,
                      ref["primaryAvailabilityRaw"].string ?? availability, identity.volumeUUID, identity.fileID, fingerprint["fileSize"].int ?? 0,
                      Int64((fingerprint["modifiedAt"].double ?? 0) * 1_000_000_000), ref["primaryContentDigest"].string, ref["videoSource"].jsonText])
            // The CUE sheet of a program lives beside the audio in the source.
            if let segment, let descriptor = segment.descriptorPath, descriptor != lastPath {
                if let sourceID, let root = sourcePaths[sourceID], let cueRelative = Self.relative(descriptor, under: root) {
                    let cue = segment.descriptorFingerprint
                    ops.add("""
                        INSERT OR IGNORE INTO media_companion (media_asset_id, role, source_id, relative_path, volume_uuid, file_id, size, mtime_ns)
                        VALUES (?, 'cue', ?, ?, ?, ?, ?, ?)
                        """, [assetID, sourceID, cueRelative, cue.identity.volumeUUID, cue.identity.fileID, cue.size, cue.mtimeNs])
                    count("companions.cue")
                } else {
                    report.anomaly("companion.outsideSource", "\(id): \(descriptor)")
                }
            }
        }
        // Alternate locations and NCM origins belong to the asset: written
        // once for a shared program.
        var ncmPending: [(identity: LJ, locationID: String, path: String?)] = []
        for alternate in firstUse ? ref["alternateLocations"].array : [] {
            if alternate["ncmSourceIdentity"].exists {
                ncmPending.append((alternate["ncmSourceIdentity"], alternate["id"].string ?? id, nil))
            }
            if !alternate["sourceMemberships"].array.isEmpty { report.anomaly("location.alternateMembership", "\(id): kept on the alternate only as last_known_path") }
            let altIdentity = LegacyFileIdentity(alternate["fingerprint"]["identity"])
            ops.add("""
                INSERT INTO media_location (id, media_asset_id, kind, file_bookmark, last_known_path, is_primary, availability,
                                            volume_uuid, file_id, size, mtime_ns, content_digest, video_source)
                VALUES (?, ?, 'referenced', ?, ?, 0, ?, ?, ?, ?, ?, ?, ?)
                """, [alternate["id"].string ?? UUID().uuidString, assetID, alternate["fileBookmarkData"].base64, alternate["lastKnownPath"].string,
                      alternate["availabilityRaw"].string ?? "unknown",
                      altIdentity.volumeUUID, altIdentity.fileID, alternate["fingerprint"]["fileSize"].int ?? 0,
                      Int64((alternate["fingerprint"]["modifiedAt"].double ?? 0) * 1_000_000_000), alternate["contentDigest"].string,
                      alternate["videoSource"].jsonText])
            count("locations.alternate")
        }

        if firstUse, ref["ncmSourceIdentity"].exists || meta["ncmSourceIdentity"].exists {
            ncmPending.append((ref["ncmSourceIdentity"].exists ? ref["ncmSourceIdentity"] : meta["ncmSourceIdentity"],
                               ref["primaryLocationID"].string ?? id, meta["ncmSourcePath"].string))
        }

        // Album: v1 grouping (D9), computed over the whole library beforehand.
        let override = meta["userMetadataOverride"]
        let credits = meta["artistCredits"].array
        let albumID = albumByTrack[id]
        if albumID == nil { report.anomaly("track.albumNotMatched", "\(id): \(meta["album"].string ?? "")") }

        // Track row: v1 top-level fields are the effective values shown today,
        // normalized like TrackColumns(candidates:fileName:).
        let trimmedTitle = meta["title"].string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let embeddedTitle = !Self.protectedFields(override).contains("title")
            ? meta["embeddedMetadataSnapshot"]["title"].string?.trimmingCharacters(in: .whitespacesAndNewlines)
            : nil
        let title = trimmedTitle.flatMap { $0.isEmpty ? nil : $0 }
            ?? embeddedTitle.flatMap { $0.isEmpty ? nil : $0 }
            ?? (fileName as NSString).deletingPathExtension
        let releaseDate = meta["releaseDate"].string.flatMap { $0.isEmpty ? nil : $0 }
        let genre = meta["genreTags"].strings.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let lyricsOffset = meta["lyricsTimeOffsetMs"].int ?? 0
        let artworkName = meta["artworkFileName"].string
        let artworkFile = artworkName.map { dir.appendingPathComponent($0) }
        let hasArtwork = artworkFile.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        let ttmlName = meta["ttmlLyricsFileName"].string
        let rawLyricsName = meta["lyricsFileName"].string
        let motion = meta["motionArtwork"]
        ops.add("""
            INSERT INTO track (id, media_asset_id, segment_index, segment_start, segment_length, segment_timescale, segment_area,
                               album_id, title, artist_display, album_title, album_artist_display, title_sort, artist_sort,
                               album_sort, year, genre, release_date, duration_ms, availability, has_lyrics, has_artwork, has_motion,
                               added_at, imported_at, import_fingerprint, import_content_digest, lyrics_offset_ms, updated_seq, search_seq)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, 1)
            """, [id, assetID, segment?.trackNumber, segment?.start, segment?.length, segment?.timeScale, segment?.area.map(String.init), albumID, title, meta["artist"].string ?? "", meta["album"].string ?? "", meta["albumArtist"].string,
                  store.collation.key(title), store.collation.key(meta["artist"].string ?? ""), store.collation.key(meta["album"].string ?? ""),
                  releaseDate.flatMap { Int($0.prefix(4)) } ?? Self.releaseYear(meta), genre, releaseDate,
                  Int64((meta["duration"].double ?? 0) * 1000), availability, ttmlName != nil || rawLyricsName != nil, hasArtwork,
                  !motion["assets"].array.isEmpty, meta["addedAt"].isoMs ?? 0, meta["importedAt"].isoMs,
                  meta["importProvenance"]["originalFingerprint"].jsonText, meta["importProvenance"]["contentDigest"].string, lyricsOffset])
        count("tracks")

        var positions: [String: Int] = [:]
        for credit in credits {
            // v1 credits carry their own UUID; the artist is found by canonical name.
            guard let canonical = credit["canonicalName"].string else { continue }
            let artistID: String
            if let known = knownArtists[canonical] {
                artistID = known
            } else {
                artistID = credit["id"].string ?? UUID().uuidString
                report.anomaly("track.creditWithoutArtist", "\(id): \(canonical), artist created from the credit")
                ops.add("INSERT OR IGNORE INTO artist (id, canonical_name, disambiguation, display_name, sort_name, updated_seq) VALUES (?, ?, '', ?, ?, 1)",
                        [artistID, canonical, credit["displayName"].string ?? "", store.collation.key(credit["displayName"].string ?? "")])
                knownArtists[canonical] = artistID
                count("artists.createdFromCredits")
            }
            let role = credit["role"].string ?? "primary"
            let position = positions[role, default: 0]
            positions[role] = position + 1
            ops.add("INSERT OR IGNORE INTO track_artist (track_id, role, position, artist_id, credited_name) VALUES (?, ?, ?, ?, ?)",
                    [id, role, position, artistID, credit["displayName"].string ?? ""])
        }
        if let mid = meta["qqMusicSongMid"].nonEmpty {
            ops.add("INSERT OR REPLACE INTO track_external_id (owner_id, provider, value) VALUES (?, 'qqmusic', ?)", [id, mid])
        }
        if let mbid = meta["musicBrainzReleaseID"].nonEmpty {
            ops.add("INSERT OR REPLACE INTO track_external_id (owner_id, provider, value) VALUES (?, 'musicbrainz.release', ?)", [id, mbid])
        }
        let stats = meta["preferenceStats"]
        if !stats.exists, let plays = meta["playCount"].int {
            // Sidecars older than preferenceStats kept only a play count.
            ops.add("INSERT INTO track_stats (track_id, play_count) VALUES (?, ?)", [id, plays])
        }
        if stats.exists {
            ops.add("""
                INSERT INTO track_stats (track_id, play_count, complete_play_count, skip_count, quick_skip_count, total_played_ms,
                                         last_played_at, last_completed_at, last_skipped_at, like_state)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [id, stats["playCount"].int ?? 0, stats["completePlayCount"].int ?? 0, stats["skipCount"].int ?? 0,
                      stats["quickSkipCount"].int ?? 0, Int64((stats["totalPlayedSeconds"].double ?? 0) * 1000),
                      stats["lastPlayedAt"].isoMs, stats["lastCompletedAt"].isoMs, stats["lastSkippedAt"].isoMs,
                      stats["manualLikeState"].string ?? "none"])
        }
        if meta["ncmConversionAssociation"].exists {
            let association = meta["ncmConversionAssociation"]
            ops.add("""
                INSERT INTO conversion_record (id, source_path, source_identity, output_media_asset_id, track_id, state, payload)
                VALUES (?, ?, ?, ?, ?, 'completed', ?)
                ON CONFLICT(id) DO UPDATE SET output_media_asset_id = coalesce(output_media_asset_id, excluded.output_media_asset_id),
                  track_id = coalesce(track_id, excluded.track_id)
                """, [association["operationID"].string ?? UUID().uuidString, association["sourcePath"].string ?? meta["ncmSourcePath"].string,
                      association["sourceIdentity"].jsonText, assetID, id, association.jsonText ?? "{}"])
        }
        for pending in ncmPending {
            ncmIdentity(&ops, pending.identity, asset: assetID, track: id, locationID: pending.locationID, sourcePath: pending.path)
        }

        trackMetadata(&ops, id: id, meta: meta)
        let info = enrichment[id.uppercased()]
        let manual = Self.protectedFields(override)

        // Static artwork (provenance-audit §3).
        let userSelected = meta["artworkIsUserSelected"].bool
        let artworkRaw = "artworkIsUserSelected:\(userSelected.map(String.init) ?? "nil")"
        if hasArtwork, let artworkFile, let hash = storeImage(&ops, artworkFile) {
            putResourceLink(&ops, ownerType: "track", ownerID: id, role: "artwork", hash: hash, format: nil,
                            .unknown(userSelected == true ? "user" : "auto", raw: artworkRaw))
        } else if userSelected == true {
            putResourceLink(&ops, ownerType: "track", ownerID: id, role: "artwork", hash: nil, format: nil, .unknown("user", raw: artworkRaw))
        } else if artworkName != nil {
            report.anomaly("track.artworkFileMissing", id)
        }

        // Lyrics.
        let lyricsManual = manual.contains("lyrics")
        if let ttmlName, let stored = storeLyrics(&ops, dir.appendingPathComponent(ttmlName), ext: "ttml") {
            let provenance: Provenance
            if lyricsManual {
                provenance = .unknown("user", raw: "manuallyEditedFields:lyrics")
            } else if let match = info?.lyrics.first(where: { $0.textHash == stored.textHash }) {
                provenance = Provenance(origin: "network", selectedBy: "auto", provider: match.provider, providerItemID: match.songID,
                                        recordedAt: info?.updatedAt, rawSource: "lyricsTTML matches result \(match.provider)")
            } else {
                provenance = .unknown(raw: "ttmlLyricsFileName")
            }
            putResourceLink(&ops, ownerType: "track", ownerID: id, role: "lyrics.ttml", hash: stored.hash, format: "ttml", provenance)
        } else if ttmlName != nil {
            report.anomaly("track.lyricsFileMissing", id)
        }
        if let rawLyricsName, let stored = storeLyrics(&ops, dir.appendingPathComponent(rawLyricsName), ext: URL(fileURLWithPath: rawLyricsName).pathExtension) {
            let type = meta["lyricsType"].string ?? "lrc"
            putResourceLink(&ops, ownerType: "track", ownerID: id, role: type == "lrc" ? "lyrics.lrc" : "lyrics.text", hash: stored.hash, format: type,
                            lyricsManual ? .unknown("user", raw: "manuallyEditedFields:lyrics") : .unknown(raw: "lyricsFileName"))
        } else if rawLyricsName != nil {
            report.anomaly("track.lyricsFileMissing", id)
        }
        if lyricsManual, ttmlName == nil, rawLyricsName == nil {
            // The user removed the lyrics on purpose.
            putResourceLink(&ops, ownerType: "track", ownerID: id, role: "lyrics.ttml", hash: nil, format: nil, .unknown("user", raw: "manuallyEditedFields:lyrics"))
        }

        if let albumID {
            // v1 finds album motion by identity (MusicAlbumMotionIdentity):
            // the record's stored identity, the sidecar's, or "named:album\0artist".
            let named = Self.namedMotionIdentity(album: meta["album"].string, albumArtist: meta["albumArtist"].string, artist: meta["artist"].string)
            let catalog = info?.appleAlbumID.map { "apple:\($0)" }
            for identity in Set([info?.albumMotionIdentity, motion["albumIdentity"].string, named, catalog].compactMap { $0 }) {
                // Committed with the batch, so a resumed track stage keeps earlier votes.
                // One row per track, so a re-processed track replaces its own vote.
                ops.add("INSERT OR REPLACE INTO migration_state (key, value) VALUES (?, 1)",
                        ["vote\u{1}\(identity)\u{1}\(albumID)\u{1}\(id)"])
            }
        }
        trackMotion(&ops, id: id, motion: motion, info: info, albumID: albumID)

        // Files in the track folder that no field points to.
        // Managed mode: the audio file and its WavPack correction moved to Media/.
        let managedName = (locator["managed"]["libraryRelativePath"].string as NSString?)?.lastPathComponent
        let correction = managedName.map { (($0 as NSString).deletingPathExtension) + ".wvc" }
        let known = Set([artworkName, ttmlName, rawLyricsName, "meta.json", managedName, correction].compactMap { $0 })
        for file in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] where !known.contains(file) && !file.hasPrefix("motion-") && !file.hasPrefix(".") {
            report.anomaly("track.unreferencedFile", "\(id)/\(file) (not migrated)")
            unmigratedUserFile("Tracks/\(id)/\(file)")
        }
    }

    /// The NCM file a location was converted from: kept as a conversion
    /// record so deletion can ignore the original too (design §10).
    func ncmIdentity(_ ops: inout Ops, _ identity: LJ, asset: String, track: String, locationID: String, sourcePath: String? = nil) {
        guard let text = identity.jsonText else { return }
        // A song rebuilt after a pause: its record lost the link with the
        // rows that were replaced.
        ops.add("""
            UPDATE conversion_record SET output_media_asset_id = ?, track_id = ?
            WHERE source_identity = ? AND state = 'completed' AND output_media_asset_id IS NULL AND track_id IS NULL
            """, [asset, track, text])
        ops.add("""
            INSERT INTO conversion_record (id, source_path, source_identity, output_media_asset_id, track_id, state, payload)
            SELECT ?, ?, ?, ?, ?, 'completed', ?
            WHERE NOT EXISTS (SELECT 1 FROM conversion_record WHERE source_identity = ?)
            """, ["location:\(locationID)", sourcePath, text, asset, track, "{\"from\":\"ncmSourceIdentity\"}", text])
    }

    /// v1 `MusicAlbumMotionIdentity` fallback key.
    static func namedMotionIdentity(album: String?, albumArtist: String?, artist: String?) -> String? {
        func normalized(_ value: String) -> String {
            value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        func primary(_ value: String) -> String {
            let pattern = #"[,，、;；/&＆（(]|\s+(?:feat\.?|ft\.?|featuring|with|x|×|vs\.?)\s+"#
            let first = value.range(of: pattern, options: [.regularExpression, .caseInsensitive]).map { String(value[..<$0.lowerBound]) } ?? value
            let trimmed = first.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? value.trimmingCharacters(in: .whitespacesAndNewlines) : trimmed
        }
        let albumKey = normalized(album ?? "")
        let artistKey = [albumArtist, artist.map(primary)].compactMap { $0 }.map(normalized).first { !$0.isEmpty } ?? ""
        return albumKey.isEmpty || artistKey.isEmpty ? nil : "named:\(albumKey)\u{0}\(artistKey)"
    }

    /// v1 `UserMetadataOverride.protectedFields`.
    static func protectedFields(_ override: LJ) -> Set<String> {
        var fields = Set(override["manuallyEditedFields"].strings)
        if override["title"].nonEmpty != nil { fields.insert("title") }
        if override["artistDisplay"].nonEmpty != nil { fields.insert("artist") }
        if override["album"].nonEmpty != nil { fields.insert("album") }
        if override["albumArtist"].nonEmpty != nil { fields.insert("albumArtist") }
        if override["albumGroupKey"].exists { fields.insert("album") }
        if override["releaseYear"].exists { fields.insert("releaseYear") }
        return fields
    }

    /// v1 `project(sidecar:)`: the user's year, else the tags', else the most confident suggestion's.
    static func releaseYear(_ meta: LJ) -> Int? {
        let override = meta["userMetadataOverride"]
        if protectedFields(override).contains("releaseYear") { return override["releaseYear"].int }
        let suggestion = meta["enrichmentSuggestions"].array.max { ($0["confidence"].double ?? 0) < ($1["confidence"].double ?? 0) }
        return meta["embeddedMetadataSnapshot"]["releaseYear"].int ?? suggestion?["releaseYear"].int
    }

    static let trackTextFields = ["title", "artist", "album", "albumArtist"]
    /// v1 `EmbeddedMetadataSnapshot` / `EnrichmentSuggestion` key for each v2 field.
    static let snapshotFields: [(field: String, key: String)] = [
        ("title", "title"), ("artist", "artistDisplay"), ("album", "album"), ("albumArtist", "albumArtist"),
        ("releaseYear", "releaseYear"), ("compilation", "compilation"), ("musicBrainzReleaseID", "musicBrainzReleaseID"),
        ("duration", "durationSeconds"),
    ]
    static let trackNetworkFields = ["releaseDate", "genreTags", "labelOrCompany", "language", "description"]
    /// v1 override key for each v2 field name.
    static let overrideKey = ["title": "title", "artist": "artistDisplay", "album": "album", "albumArtist": "albumArtist", "releaseYear": "releaseYear"]

    func trackMetadata(_ ops: inout Ops, id: String, meta: LJ) {
        let override = meta["userMetadataOverride"]
        let manual = Self.protectedFields(override)
        let editedAt = override["editedAt"].isoMs
        let source = meta["metadataSource"].nonEmpty
        let sourceNote = source.map { ";metadataSource=\($0)" } ?? ""

        // Layer 1: embedded snapshot.
        let embedded = meta["embeddedMetadataSnapshot"]
        let embeddedMap = Dictionary(uniqueKeysWithValues: Self.snapshotFields.map { ($0.field, $0.key) })
        if embedded.exists {
            for (field, key) in Self.snapshotFields where embedded[key].exists {
                putMetadata(&ops, type: "track", id: id, field: field, value: embedded[key].databaseValue,
                            Provenance(origin: "embedded", selectedBy: "auto", recordedAt: embedded["capturedAt"].isoMs, rawSource: "embeddedMetadataSnapshot"))
            }
        }
        // v1 enrichment suggestions (folder inference and the like) rank
        // below the tags, as in v1 `project(sidecar:)`. The most confident
        // one per provider is written last and so kept.
        for suggestion in meta["enrichmentSuggestions"].array.sorted(by: { ($0["confidence"].double ?? 0) < ($1["confidence"].double ?? 0) }) {
            let provenance = Provenance(origin: "inferred", selectedBy: "auto", provider: suggestion["source"].string ?? "",
                                        providerItemID: suggestion["id"].string, confidence: suggestion["confidence"].double,
                                        recordedAt: suggestion["createdAt"].isoMs, rawSource: "enrichmentSuggestions")
            for (field, key) in Self.snapshotFields where key != "durationSeconds" && suggestion[key].exists {
                putMetadata(&ops, type: "track", id: id, field: field, value: suggestion[key].databaseValue, provenance)
            }
            count("metadata.inferredSuggestions")
        }
        // Layer 2: user corrections. Value from the override when it has
        // the field, else from the sidecar field the user edited in place.
        for field in manual.sorted() {
            if field == "lyrics" { continue } // a resource choice, see lyrics links
            let value: DBValue
            if let key = Self.overrideKey[field], override[key].exists {
                value = override[key].databaseValue
            } else if field == "lyricsTimeOffsetMs" {
                value = meta["lyricsTimeOffsetMs"].int
            } else if field == "artist" {
                value = meta["artist"].databaseValue
            } else {
                value = meta[field].databaseValue
            }
            putMetadata(&ops, type: "track", id: id, field: field, value: value, .user(at: editedAt, raw: "userMetadataOverride\(sourceNote)"))
        }
        if let group = override["albumGroupKey"].string {
            putMetadata(&ops, type: "track", id: id, field: "albumGroupKey", value: group, .user(at: editedAt, raw: "userMetadataOverride.albumGroupKey"))
        }
        // D7: every display value v1 shows that the user did not set is kept
        // as a `legacy` row, so the display does not change; source rows are
        // written beside it when v1 recorded the source.
        let fetchedAt = meta["metadataFetchedAt"].isoMs
        for field in Self.trackTextFields where !manual.contains(field) {
            let value = meta[field]
            guard value.exists, value.string != "" || field == "title" else { continue }
            let tag = embedded.exists ? embedded[embeddedMap[field]!] : LJ(nil)
            let raw: String
            if tag.exists { raw = tag.string == value.string ? "v1.sidecar;equalsEmbedded" : "v1.sidecar;differsFromEmbedded\(sourceNote)" }
            else { raw = embedded.exists ? "v1.sidecar;notInEmbedded\(sourceNote)" : "v1.sidecar;noEmbeddedSnapshot\(sourceNote)" }
            putMetadata(&ops, type: "track", id: id, field: field, value: value.databaseValue, .legacy(provider: nil, raw: raw))
        }
        // The lyrics offset is set in the lyrics panel; v1 marks only some
        // of those edits as manual. The rest is kept as shown (D7).
        if let offset = meta["lyricsTimeOffsetMs"].int, offset != 0, !manual.contains("lyricsTimeOffsetMs") {
            putMetadata(&ops, type: "track", id: id, field: "lyricsTimeOffsetMs", value: offset, .legacy(provider: nil, raw: "v1.sidecar;lyricsPanel"))
        }
        if let mbid = meta["musicBrainzReleaseID"].nonEmpty, !manual.contains("musicBrainzReleaseID") {
            putMetadata(&ops, type: "track", id: id, field: "musicBrainzReleaseID", value: mbid, .legacy(provider: nil, raw: "v1.sidecar;promotedRoot"))
        }
        for field in Self.trackNetworkFields + ["metadataSource", "metadataFetchedAt", "metadataConfidence"] where !manual.contains(field) && meta[field].exists {
            let value = meta[field].databaseValue
            putMetadata(&ops, type: "track", id: id, field: field, value: value,
                        .legacy(provider: source, raw: source.map { "metadataSource:\($0)" } ?? "v1.sidecar;noMetadataSource", at: fetchedAt))
            if let source {
                let isBookkeeping = field.hasPrefix("metadata")
                putMetadata(&ops, type: "track", id: id, field: field, value: value,
                            Provenance(origin: "network", selectedBy: "auto", provider: source, confidence: isBookkeeping ? nil : meta["metadataConfidence"].double,
                                       recordedAt: fetchedAt, rawSource: isBookkeeping ? field : "metadataSource:\(source)"))
            }
        }
    }

    func motionFile(_ relative: String) -> URL? {
        for base in [legacy, legacy.appendingPathComponent("Enrichment")] {
            let file = base.appendingPathComponent(relative)
            if FileManager.default.fileExists(atPath: file.path) { return file }
        }
        return nil
    }

    /// Clones one motion file into `Motion/` and writes its `motion_link`.
    func putMotion(_ ops: inout Ops, ownerType: String, ownerID: String, asset: LJ, _ provenance: Provenance) {
        let variant = asset["kind"].string ?? "square"
        guard let relative = asset["relativePath"].string, let file = motionFile(relative) else {
            report.anomaly("motion.fileMissing", "\(ownerType) \(ownerID): \(asset["relativePath"].string ?? "nil")")
            report.files.missing += 1
            return
        }
        do {
            let ext = file.pathExtension.isEmpty ? "mp4" : file.pathExtension.lowercased()
            let stored = try store.motion.storeFile(at: file, ext: ext)
            switch stored.cloned {
            case true?: report.files.motionCloned += 1
            case false?: report.files.motionCopied += 1
            case nil: report.files.motionDeduped += 1
            }
            ops.add("INSERT OR IGNORE INTO motion_artwork (hash, ext, byte_size, width, height) VALUES (?, ?, ?, ?, ?)",
                    [stored.hash, ext, stored.byteSize, asset["width"].int, asset["height"].int])
            // D11: alignment records name the video by path; keep the path → hash map.
            ops.add("INSERT OR REPLACE INTO migration_state (key, value) VALUES (?, ?)", ["motionPath\u{1}\(legacyRelative(file))", stored.hash])
            ops.add("INSERT OR REPLACE INTO motion_link (owner_type, owner_id, variant, motion_hash, loop_start_ms, loop_duration_ms, \(Provenance.columns)) VALUES (?, ?, ?, ?, ?, ?, \(Provenance.placeholders))",
                    [ownerType, ownerID, variant, stored.hash, asset["startTime"].double.map { Int64($0 * 1000) },
                     asset["duration"].double.map { Int64($0 * 1000) }] + provenance.values)
        } catch {
            report.anomaly("motion.unreadable", file.path)
        }
    }

    func motionProvenance(asset: LJ, selectedBy: String, info: TrackEnrichment?, manualSource: String?) -> Provenance {
        let url = asset["sourceURL"].string ?? ""
        if url.hasPrefix("importedVideo:") {
            return Provenance(origin: "user_file", selectedBy: selectedBy, providerItemID: String(url.dropFirst("importedVideo:".count)),
                              rawSource: manualSource.map { "manualMotionSelection:\($0)" } ?? "importedVideo")
        }
        let match = info?.motionProvider[url]
        // A provider-named manual selection (e.g. appleWeb) names the provider itself.
        let provider = match?.provider ?? manualSource.flatMap { ["manual", "manualImport"].contains($0) ? nil : $0 } ?? ""
        return Provenance(origin: url.isEmpty ? "unknown" : "network", selectedBy: selectedBy, provider: provider,
                          providerItemID: match?.songID, sourceURL: url.isEmpty ? nil : url, matchKind: match?.matchKind,
                          recordedAt: info?.updatedAt,
                          rawSource: manualSource.map { "manualMotionSelection:\($0)" } ?? (url.isEmpty ? "motionArtwork without sourceURL" : "motionArtwork"))
    }

    func trackMotion(_ ops: inout Ops, id: String, motion: LJ, info: TrackEnrichment?, albumID: String?) {
        let assets = motion["assets"].array
        let manual = info?.manualMotion
        let userSelected = motion["isUserSelected"].bool == true || manual != nil
        if assets.isEmpty {
            if let manual, manual.urls.isEmpty {
                // The user chose "no motion artwork".
                for variant in ["square", "tall"] {
                    ops.add("INSERT OR REPLACE INTO motion_link (owner_type, owner_id, variant, motion_hash, \(Provenance.columns)) VALUES ('track', ?, ?, NULL, \(Provenance.placeholders))",
                            [id, variant] + Provenance(origin: "unknown", selectedBy: "user", rawSource: "manualMotionSelection:\(manual.source):none").values)
                }
            }
            return
        }
        // Album motion shown on a track without its own choice is the album's,
        // not the track's (design §6): record the album link instead.
        let inherited = !userSelected && assets.allSatisfy { ($0["relativePath"].string ?? "").hasPrefix("AlbumAssets/") }
        if inherited, let identity = motion["albumIdentity"].string {
            ops.add("INSERT OR IGNORE INTO migration_state (key, value) VALUES (?, ?)", ["fallback\u{1}\(identity)", motion.jsonText])
            count("motion.trackInheritsAlbum")
            return
        }
        for asset in assets {
            putMotion(&ops, ownerType: "track", ownerID: id, asset: asset,
                      motionProvenance(asset: asset, selectedBy: userSelected ? "user" : "auto", info: info, manualSource: manual?.source))
        }
        if let catalog = motion["catalogAlbumID"].string, let albumID {
            ops.add("INSERT OR IGNORE INTO entity_external_id (owner_type, owner_id, provider, value) VALUES ('album', ?, 'appleMusic', ?)", [albumID, catalog])
        }
    }

    // MARK: Album numbering and album motion

    func migrateAlbumTrackNumbers() throws {
        var ops = Ops()
        let tracks = try store.pool.read { db in Set(try String.fetchAll(db, sql: "SELECT id FROM track")) }
        for dir in children("Albums") where isDirectory(dir) {
            // A damaged one is in the report since the album stage.
            guard let meta = try? LJ.load(dir.appendingPathComponent("meta.json")), let id = meta["id"].string else { continue }
            let flat = meta["catalogTrackNumbers"].array
            for pair in stride(from: 0, to: flat.count - 1, by: 2) {
                guard let trackID = flat[pair].string, let number = flat[pair + 1].int else { continue }
                guard tracks.contains(trackID) else { report.anomaly("album.trackNumberOrphan", "\(id) → \(trackID)"); continue }
                ops.add("INSERT OR REPLACE INTO album_track_number (album_id, track_id, number) VALUES (?, ?, ?)", [id, trackID, number])
            }
        }
        try store.pool.write { db in try ops.apply(db) }
    }

    func migrateAlbumMotion() throws {
        var votes: [String: [String: Int]] = [:]
        var fallback: [String: LJ] = [:]
        for row in try store.pool.read({ db in try Row.fetchAll(db, sql: "SELECT key, value FROM migration_state WHERE key LIKE 'vote%' OR key LIKE 'fallback%'") }) {
            let parts = (row["key"] as String).split(separator: "\u{1}", omittingEmptySubsequences: false).map(String.init)
            if parts[0] == "vote", parts.count == 4 {
                votes[parts[1], default: [:]][parts[2], default: 0] += 1
            } else if parts[0] == "fallback", parts.count == 2, let text = row["value"] as String? {
                fallback[parts[1]] = LJ(try? JSONSerialization.jsonObject(with: Data(text.utf8)))
            }
        }
        func album(for identity: String) -> String? {
            // Most tracks win; ties go to the smaller ID so reruns agree.
            votes[identity]?.max { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }?.key
        }
        var ops = Ops()
        var covered: Set<String> = []
        for file in children("Enrichment/Albums") where file.pathExtension == "json" {
            guard let record = load(file, kind: "albumMotion"), let identity = record["identity"].string else { continue }
            let aliases = [identity] + (record["alias"].string.map { [$0] } ?? record["alias"].strings)
            covered.formUnion(aliases)
            guard let albumID = aliases.lazy.compactMap(album(for:)).first else {
                // D8: album outside the library (external playback). A user
                // choice goes to the global store with its files; an automatic
                // match is cache and is dropped.
                if record["isUserSelected"].bool == true {
                    try globalAlbumMotion(identity: identity, record: record)
                } else {
                    dropped("cache.externalAlbumMotion")
                }
                continue
            }
            let selectedBy = record["isUserSelected"].bool == true ? "user" : "auto"
            let assets = record["assets"].array
            if assets.isEmpty, selectedBy == "user" {
                for variant in ["square", "tall"] {
                    ops.add("INSERT OR REPLACE INTO motion_link (owner_type, owner_id, variant, motion_hash, \(Provenance.columns)) VALUES ('album', ?, ?, NULL, \(Provenance.placeholders))",
                            [albumID, variant] + Provenance(origin: "unknown", selectedBy: "user", rawSource: "albumMotion:none").values)
                }
            }
            for asset in assets {
                putMotion(&ops, ownerType: "album", ownerID: albumID, asset: asset,
                          motionProvenance(asset: asset, selectedBy: selectedBy, info: nil, manualSource: nil))
            }
            if let catalog = record["catalogAlbumID"].string {
                ops.add("INSERT OR IGNORE INTO entity_external_id (owner_type, owner_id, provider, value) VALUES ('album', ?, 'appleMusic', ?)", [albumID, catalog])
            }
            count("albumMotion")
        }
        // Inherited track motion whose album record is gone: keep it on the album.
        for identity in fallback.keys.sorted() where !covered.contains(identity) {
            guard let albumID = album(for: identity) else { continue }
            report.anomaly("albumMotion.recordMissing", "\(identity): album link rebuilt from track sidecar")
            for asset in fallback[identity]!["assets"].array {
                putMotion(&ops, ownerType: "album", ownerID: albumID, asset: asset,
                          motionProvenance(asset: asset, selectedBy: "auto", info: nil, manualSource: nil))
            }
        }
        try store.pool.write { db in try ops.apply(db) }
    }

    // MARK: Playlists and ordering

    /// A playlist's members by stored position. v1 shows the songs its custom
    /// order places, then the others by when they joined; descending puts
    /// the others on top, latest first.
    static func playlistOrder(_ playlist: LJ, tracks: Set<String>) -> [String] {
        var joined: [(id: String, at: Int64)] = []
        var known: Set<String> = []
        for item in playlist["items"].array {
            guard let id = item["trackID"].string, tracks.contains(id), known.insert(id).inserted else { continue }
            joined.append((id, item["addedAt"].isoMs ?? 0))
        }
        let choice = sortChoice(scope: "playlist", json: playlist)
        var placed: Set<String> = []
        var order = playlist["customTrackOrder"].strings.filter { known.contains($0) && placed.insert($0).inserted }
        if order.isEmpty, choice?.key == "custom" { (order, placed) = (joined.map(\.id), known) }
        let others = joined.enumerated().filter { !placed.contains($0.element.id) }
            .sorted { ($0.element.at, $0.offset) < ($1.element.at, $1.offset) }.map(\.element.id)
        // Never arranged: as the songs were added.
        if order.isEmpty { return joined.map(\.id) }
        return (isCustomReversed(choice) ? order.reversed() : order) + others
    }

    private static func playlistPositions(_ playlist: LJ, tracks: Set<String>) -> [String: Int] {
        Dictionary(uniqueKeysWithValues: playlistOrder(playlist, tracks: tracks).enumerated().map { ($1, $0) })
    }

    func migratePlaylists() throws {
        loadBindings()
        let tracks = try store.pool.read { db in Set(try String.fetchAll(db, sql: "SELECT id FROM track")) }
        var memberships: [String: LJ] = [:]
        if let file = load(url("Sources/playlist-memberships.json"), kind: "memberships") {
            for item in file["memberships"].array {
                guard let playlist = item["playlistID"].string, let track = item["trackID"].string else { continue }
                memberships["\(playlist)/\(track)"] = item
            }
        }
        var ops = Ops()
        // Rebuilt whole when the stage runs again (resume after a change).
        ops.add("DELETE FROM playlist", [])
        var seenMemberships: Set<String> = []
        for file in children("Playlists") where file.pathExtension == "json" {
            guard let playlist = load(file, kind: "playlist"), let id = playlist["id"].string else { continue }
            let mode = playlist["headerArtworkSource"].string ?? "none"
            ops.add("INSERT INTO playlist (id, name, description, artwork_mode, generated_artwork_signature, updated_seq, created_at) VALUES (?, ?, ?, ?, ?, 1, ?)",
                    [id, playlist["name"].string ?? "", playlist["description"].string,
                     ["custom", "generated", "none"].contains(mode) ? mode : "none",
                     playlist["generatedArtworkSignature"].string, playlist["createdAt"].isoMs])
            count("playlists")
            let ownBindings = bindings.filter { $0.playlistID == id }
            for binding in ownBindings {
                ops.add("INSERT INTO playlist_source_binding (id, playlist_id, source_id, relative_path, monitor_policy, created_at) VALUES (?, ?, ?, ?, ?, ?)",
                        [binding.id, id, binding.sourceID, (binding.json["relativePath"].string ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/")),
                         binding.json["monitorPolicy"].string ?? "inherit", binding.json["createdAt"].isoMs])
                for track in binding.json["excludedTrackIDs"].strings where tracks.contains(track) {
                    ops.add("INSERT OR IGNORE INTO binding_exclusion (binding_id, track_id) VALUES (?, ?)", [binding.id, track])
                }
                count("playlistBindings")
            }
            let bindingIDs = Set(ownBindings.map(\.id))
            let positions = Self.playlistPositions(playlist, tracks: tracks)
            var inPlaylist: Set<String> = []
            for item in playlist["items"].array {
                guard let track = item["trackID"].string else { continue }
                guard tracks.contains(track) else { report.anomaly("playlist.orphanItem", "\(id) → \(track)"); continue }
                guard inPlaylist.insert(track).inserted else { report.anomaly("playlist.duplicateItem", "\(id) → \(track)"); continue }
                let membership = memberships["\(id)/\(track)"]
                seenMemberships.insert("\(id)/\(track)")
                ops.add("INSERT INTO playlist_entry (playlist_id, track_id, position, added_at, manual) VALUES (?, ?, ?, ?, ?)",
                        [id, track, positions[track], item["addedAt"].isoMs ?? membership?["addedAt"].isoMs, membership?["manual"].bool ?? true])
                for binding in membership?["sourceBindingIDs"].strings ?? [] where bindingIDs.contains(binding) {
                    ops.add("INSERT OR IGNORE INTO playlist_entry_source (playlist_id, track_id, binding_id) VALUES (?, ?, ?)", [id, track, binding])
                }
                for binding in membership?["excludedBindingIDs"].strings ?? [] where bindingIDs.contains(binding) {
                    ops.add("INSERT OR IGNORE INTO binding_exclusion (binding_id, track_id) VALUES (?, ?)", [binding, track])
                }
            }
            count("playlistEntries", inPlaylist.count)
            sortOrder(&ops, scope: "playlist", id: id, json: playlist, customKey: nil)
            // Header artwork: both files are kept when present; the mode says which shows.
            let directory = file.deletingLastPathComponent()
            if let name = playlist["customHeaderArtworkFileName"].string ?? Optional("\(id)_custom.png"),
               let hash = storeImage(&ops, directory.appendingPathComponent(name)) {
                putResourceLink(&ops, ownerType: "playlist", ownerID: id, role: "playlist.custom", hash: hash, format: nil,
                                Provenance(origin: "user_file", selectedBy: "user", rawSource: "headerArtworkSource:\(mode)"))
            } else if mode == "custom" {
                report.anomaly("playlist.customArtworkMissing", id)
            }
            if let name = playlist["generatedHeaderArtworkFileName"].string ?? Optional("\(id)_generated.png"),
               let hash = storeImage(&ops, directory.appendingPathComponent(name)) {
                putResourceLink(&ops, ownerType: "playlist", ownerID: id, role: "playlist.generated", hash: hash, format: nil,
                                Provenance(origin: "generated", selectedBy: "auto", rawSource: "headerArtworkSource:\(mode)"))
            }
        }
        let leftover = Set(memberships.keys).subtracting(seenMemberships)
        for key in leftover.sorted().prefix(5) { report.anomaly("membership.notInPlaylist", key) }
        if leftover.count > 5 { report.anomalies["membership.notInPlaylist"]?.count = leftover.count }
        try store.pool.write { db in try ops.apply(db) }
    }

    func migrateOrdering() throws {
        guard let ordering = load(url("Settings/ordering.json"), kind: "ordering") else { return }
        var ops = Ops()
        for scope in ordering.keys where ordering[scope]["sortKey"].exists {
            sortOrder(&ops, scope: scope, id: "", json: ordering[scope], customKey: "customItemOrder")
        }
        try store.pool.write { db in try ops.apply(db) }
    }

    // MARK: Enrichment snapshots, conversions, history, analysis

    func migrateEnrichmentRecords() throws {
        var batch = Ops()
        for file in children("Enrichment/Records") where file.pathExtension == "json" {
            autoreleasepool {
                guard let data = try? Data(contentsOf: file),
                      let record = try? LJ(JSONSerialization.jsonObject(with: data)),
                      let key = record["query"]["key"].string else {
                    report.anomaly("enrichment.unreadable", file.lastPathComponent); return
                }
                // D8/D10: external playback snapshots are match results, a
                // cache outside any library; user choices there go to the
                // global store (external stage).
                let entity = String(key.prefix { $0 != ":" })
                guard ["track", "album", "artist"].contains(entity) else {
                    if record["manualMotionSelection"].exists || record["manualArtworkSelection"].exists {
                        report.anomaly("enrichment.externalManualSelection", "\(key): user selection in an external record (not migrated)")
                        unmigratedUserFile(legacyRelative(file) + " (manual selection on an external record)")
                    }
                    dropped("cache.externalEnrichment")
                    return
                }
                // Payload kept byte for byte: every provider snapshot survives.
                batch.add("INSERT INTO enrichment_record (query_key, entity_type, payload, fetched_at) VALUES (?, ?, ?, ?) ON CONFLICT(query_key) DO UPDATE SET payload = excluded.payload, fetched_at = excluded.fetched_at",
                          [key, String(key.prefix { $0 != ":" }), String(decoding: data, as: UTF8.self), record["updatedAt"].isoMs])
                count("enrichmentRecords")
            }
            if batch.items.count >= batchSize {
                try store.pool.write { db in try batch.apply(db) }
                batch = Ops()
            }
        }
        try store.pool.write { db in try batch.apply(db) }
    }

    func migrateConversions() throws {
        guard let file = load(url("Sources/ncm-conversions.json"), kind: "conversions") else { return }
        let tracks = try store.pool.read { db in Set(try String.fetchAll(db, sql: "SELECT id FROM track")) }
        var ops = Ops()
        for record in file["records"].array {
            guard let id = record["id"].string else { continue }
            let track = record["trackID"].string.flatMap { tracks.contains($0) ? $0 : nil }
            ops.add("""
                INSERT INTO conversion_record (id, source_path, source_identity, output_media_asset_id, track_id, state, payload)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET payload = excluded.payload, state = excluded.state,
                  source_path = coalesce(excluded.source_path, source_path),
                  output_media_asset_id = coalesce(output_media_asset_id, excluded.output_media_asset_id),
                  track_id = coalesce(track_id, excluded.track_id)
                """, [id, record["sourcePath"].string, record["sourceIdentity"].jsonText, track, track,
                      record["state"].string ?? "unknown", record.jsonText ?? "{}"])
            count("conversions")
        }
        // Location-level NCM identities already covered by a real record.
        ops.add("""
            DELETE FROM conversion_record WHERE id LIKE 'location:%'
              AND source_identity IN (SELECT source_identity FROM conversion_record WHERE id NOT LIKE 'location:%')
            """)
        try store.pool.write { db in try ops.apply(db) }
    }

    /// The v1 history is a SwiftData store in WAL mode. Even a read-only
    /// SQLite open maps and may write its `-shm`, so the three files are
    /// copied into Staging first and read there (old library stays untouched).
    /// v1's scores are not carried over: the history gives new ones.
    func migrateHistory() throws {
        try importHistory()
        try store.pool.write { db in _ = try ListeningScore.refresh(db, nil) }
    }

    private func importHistory() throws {
        let source = url("PlaybackHistory/PlaybackHistory.sqlite")
        guard FileManager.default.fileExists(atPath: source.path) else { return }
        let copy = target.appendingPathComponent("Staging/legacy-history", isDirectory: true)
        try? FileManager.default.removeItem(at: copy)
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        for suffix in ["", "-wal", "-shm"] {
            let file = URL(fileURLWithPath: source.path + suffix)
            if FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.copyItem(at: file, to: copy.appendingPathComponent("PlaybackHistory.sqlite" + suffix))
            }
        }
        defer { try? FileManager.default.removeItem(at: copy) }
        let queue = try DatabaseQueue(path: copy.appendingPathComponent("PlaybackHistory.sqlite").path)
        let tracks = try store.pool.read { db in Set(try String.fetchAll(db, sql: "SELECT id FROM track")) }
        // Rebuilt whole: rows without a v1 UUID could not be matched on a rerun.
        try store.pool.write { db in try db.execute(sql: "DELETE FROM playback_event") }
        // Pages of 1,000 rows: memory does not depend on the history length.
        var lastPK: Int64 = -1
        var total = 0
        var gone = 0
        while true {
            try checkCancelled()
            let rows = try queue.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT Z_PK, ZID, ZPLAYEDAT, ZPLAYEDSECONDS, ZDURATION, ZTITLE, ZARTIST, ZALBUM, ZTRACKID
                    FROM ZPLAYBACKHISTORYRECORD WHERE Z_PK > ? ORDER BY Z_PK LIMIT 1000
                    """, arguments: [lastPK])
            }
            guard let last = rows.last else { break }
            lastPK = last["Z_PK"]
            total += rows.count
            try store.pool.write { db in
                for row in rows {
                    var trackID: String?
                    if let blob = row["ZTRACKID"] as Data?, blob.count == 16 {
                        let uuid = blob.withUnsafeBytes { UUID(uuid: $0.load(as: uuid_t.self)) }.uuidString
                        if tracks.contains(uuid) { trackID = uuid } else { gone += 1 }
                    }
                    let playedAt = ((row["ZPLAYEDAT"] as Double?) ?? 0) + Date.timeIntervalBetween1970AndReferenceDate
                    // The v1 record UUID makes a resumed stage idempotent.
                    let eventID = (row["ZID"] as Data?).flatMap { $0.count == 16 ? $0.withUnsafeBytes { UUID(uuid: $0.load(as: uuid_t.self)) }.uuidString : nil }
                    try db.execute(sql: "INSERT OR IGNORE INTO playback_event (event_uuid, track_id, played_at, played_ms, duration_ms, title, artist, album) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                                   arguments: [eventID, trackID, Int64(playedAt * 1000), (row["ZPLAYEDSECONDS"] as Double?).map { Int64($0 * 1000) },
                                               (row["ZDURATION"] as Double?).map { Int64($0 * 1000) },
                                               row["ZTITLE"] as String?, row["ZARTIST"] as String?, row["ZALBUM"] as String?])
                }
            }
        }
        // Assigned, not added: a rerun of this stage reads the whole history again.
        report.counts["history"] = total
        report.counts["history.trackGone"] = gone
    }
}

public enum MigrationError: Error, Equatable {
    case incompatible(String)
    /// An older Muci has the library open (its writer lock is held).
    case legacyInUse
    /// Stopped by `MigrationControl.cancel()`; run again to resume.
    case cancelled
}

extension JSONEncoder {
    static var pretty: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}
