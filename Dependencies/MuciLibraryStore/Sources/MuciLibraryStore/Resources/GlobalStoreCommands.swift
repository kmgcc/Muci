import Foundation
import GRDB

/// A song played from outside the library (design §2.3, D8).
public struct ExternalItem: Sendable, Equatable {
    public var key: String
    public var title: String?
    public var artist: String?
    public var album: String?
    public var durationMs: Int64?
    public var lastSeenAt: Int64?

    public init(key: String, title: String? = nil, artist: String? = nil, album: String? = nil,
                durationMs: Int64? = nil, lastSeenAt: Int64? = nil) {
        self.key = key
        self.title = title
        self.artist = artist
        self.album = album
        self.durationMs = durationMs
        self.lastSeenAt = lastSeenAt
    }
}

/// A user override of one field. `value == nil`: the user cleared it.
public struct ExternalValue: Sendable, Equatable {
    public var value: FieldValue?
    public var provenance: RecordedSource
}

/// Everything the user chose for one external item.
public struct ExternalSelection: Sendable, Equatable {
    public var item: ExternalItem
    public var values: [String: ExternalValue]
    public var resources: [ResourceLink]
    /// Motion artwork chosen for this item itself (album choices are read
    /// with `motionLinks(owner:)` and an album identity).
    public var motion: [MotionLink]

    public var artwork: ResourceLink? { resources.first { $0.role == "artwork" } }
}

/// The user's choices for external playback (D8). It keeps user rows only:
/// automatic matches belong in `ExternalPlaybackCache` and are refused
/// here. One process writes it (the app); reads may come from anywhere.
///
/// Files are stored first, then a command links them, as in a library.
/// Content nothing points at waits 24 hours in `file_gc`, then goes.
extension GlobalStore {
    public static let gcGraceMs: Int64 = LibraryStore.gcGraceMs

    /// The key motion artwork is chosen under for an album: the Apple
    /// catalog ID when known, else `named:<album>\0<artist>` (v1 rules).
    public static func albumIdentity(album: String?, albumArtist: String?, artist: String?, appleAlbumID: String? = nil) -> String? {
        if let appleAlbumID, !appleAlbumID.isEmpty { return "apple:\(appleAlbumID)" }
        return LegacyMigrator.namedMotionIdentity(album: album, albumArtist: albumArtist, artist: artist)
    }

    private static func requireUser(_ source: ValueSource) throws {
        try source.validate()
        guard source.userSelected else {
            throw CommandError.invalid("the global store keeps the user's choices only; automatic matches go to the cache")
        }
    }

    private static func provenanceArguments(_ source: ValueSource) -> StatementArguments {
        [source.origin.rawValue, source.selectedBy, source.provider, source.providerItemID, source.sourceURL,
         source.confidence, source.matchKind, source.recordedAt]
    }

    private static let provenanceUpdate = """
        origin = excluded.origin, selected_by = excluded.selected_by, provider = excluded.provider,
        provider_item_id = excluded.provider_item_id, source_url = excluded.source_url, confidence = excluded.confidence,
        match_kind = excluded.match_kind, recorded_at = excluded.recorded_at, raw_source = NULL
        """

    private static func requireItem(_ db: Database, _ key: String) throws {
        guard try Bool.fetchOne(db, sql: "SELECT 1 FROM external_item WHERE key = ?", arguments: [key]) == true else {
            throw CommandError.notFound(key)
        }
    }

    // MARK: Items

    /// Records an item as seen. Known fields are kept when the new value is nil.
    public func upsertItem(_ item: ExternalItem) async throws {
        try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO external_item (key, title, artist, album, duration_ms, last_seen_at) VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(key) DO UPDATE SET
                  title = coalesce(excluded.title, title), artist = coalesce(excluded.artist, artist),
                  album = coalesce(excluded.album, album), duration_ms = coalesce(excluded.duration_ms, duration_ms),
                  last_seen_at = max(coalesce(excluded.last_seen_at, 0), coalesce(last_seen_at, 0))
                """, arguments: [item.key, item.title, item.artist, item.album, item.durationMs, item.lastSeenAt])
        }
    }

    /// Forgets an item and every choice made for it.
    public func removeItem(key: String) async throws {
        try await pool.write { db in
            let hashes = try String.fetchAll(db, sql: "SELECT resource_hash FROM external_resource_link WHERE owner_key = ? AND resource_hash IS NOT NULL",
                                             arguments: [key])
            let motion = try String.fetchAll(db, sql: "SELECT motion_hash FROM external_motion_link WHERE owner_key = ? AND motion_hash IS NOT NULL",
                                             arguments: [key])
            try db.execute(sql: "DELETE FROM external_resource_link WHERE owner_key = ?", arguments: [key])
            try db.execute(sql: "DELETE FROM external_motion_link WHERE owner_key = ?", arguments: [key])
            try db.execute(sql: "DELETE FROM external_item WHERE key = ?", arguments: [key])
            for hash in hashes { try Self.release(db, area: .artwork, hash: hash) }
            for hash in motion { try Self.release(db, area: .motion, hash: hash) }
        }
    }

    // MARK: Field overrides

    /// The user's value for a field; `nil` keeps the field empty on purpose.
    public func setValue(key: String, field: MetadataField, value: FieldValue?, source: ValueSource) async throws {
        try Self.requireUser(source)
        try await pool.write { db in
            try Self.requireItem(db, key)
            var arguments: StatementArguments = [key, field.rawValue, value?.databaseValue]
            arguments += Self.provenanceArguments(source)
            try db.execute(sql: """
                INSERT INTO external_value (key, field, value, \(ValueSource.columns)) VALUES (?, ?, ?, \(ValueSource.placeholders))
                ON CONFLICT(key, field) DO UPDATE SET value = excluded.value, \(Self.provenanceUpdate)
                """, arguments: arguments)
        }
    }

    /// Drops the override: playback goes back to automatic values.
    public func resetValue(key: String, field: MetadataField) async throws {
        try await pool.write { db in
            try db.execute(sql: "DELETE FROM external_value WHERE key = ? AND field = ?", arguments: [key, field.rawValue])
        }
    }

    // MARK: Storing content

    public func storeArtwork(data: Data, ext: String, originalFileName: String? = nil) throws -> String {
        let ext = LibraryStore.normalizedExt(ext, fallback: "img")
        let hash = try artwork.store(data, ext: ext)
        try storedImage(hash: hash, ext: ext, size: Int64(data.count), name: originalFileName)
        return hash
    }

    public func storeArtworkFile(at file: URL) throws -> String {
        let ext = LibraryStore.normalizedExt(file.pathExtension, fallback: "img")
        let stored = try artwork.storeFile(at: file, ext: ext)
        try storedImage(hash: stored.hash, ext: ext, size: stored.byteSize, name: file.lastPathComponent)
        return stored.hash
    }

    public func storeMotionFile(at file: URL, width: Int? = nil, height: Int? = nil, durationMs: Int64? = nil) throws -> String {
        let ext = LibraryStore.normalizedExt(file.pathExtension, fallback: "mov")
        let stored = try motion.storeFile(at: file, ext: ext)
        try pool.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO motion_artwork (hash, ext, byte_size, width, height, duration_ms, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
                           arguments: [stored.hash, ext, stored.byteSize, width, height, durationMs, LibraryStore.nowMs()])
            try Self.release(db, area: .motion, hash: stored.hash)
        }
        return stored.hash
    }

    /// Rows for a stored image. Until a command links it the content is a
    /// GC candidate, so an abandoned choice does not stay for good. A crash
    /// between the file and this row leaves a file `scanOrphans` finds.
    private func storedImage(hash: String, ext: String, size: Int64, name: String?) throws {
        let pixels = ImageProbe.size(of: artwork.url(hash: hash, ext: ext))
        try pool.write { db in
            try db.execute(sql: """
                INSERT OR IGNORE INTO resource (hash, kind, storage, ext, mime, byte_size, original_file_name, width, height)
                VALUES (?, 'image', 'file', ?, ?, ?, ?, ?, ?)
                """, arguments: [hash, ext, ImageProbe.mime(ext: ext), size, name, pixels?.0, pixels?.1])
            try Self.release(db, area: .artwork, hash: hash)
        }
    }

    // MARK: Artwork and lyrics

    /// The user's artwork for an item; `nil` means "no artwork".
    public func setArtwork(key: String, hash: String?, source: ValueSource) async throws {
        try Self.requireUser(source)
        try await pool.write { db in
            try Self.requireItem(db, key)
            if let hash, try Bool.fetchOne(db, sql: "SELECT 1 FROM resource WHERE hash = ? AND kind = 'image'", arguments: [hash]) != true {
                throw CommandError.notFound(hash)
            }
            try Self.putLink(db, key: key, role: "artwork", hash: hash, format: nil, source: source)
        }
    }

    /// The user's lyrics for an item (one format at a time); `nil` text
    /// means "no lyrics".
    public func setLyrics(key: String, format: LyricsFormat, text: String?, source: ValueSource) async throws {
        try Self.requireUser(source)
        try await pool.write { db in
            try Self.requireItem(db, key)
            var hash: String?
            if let text, !text.isEmpty {
                let data = Data(text.utf8)
                let digest = HashFileArea.sha256(data)
                try db.execute(sql: "INSERT OR IGNORE INTO resource (hash, kind, storage, ext, byte_size) VALUES (?, 'lyrics', 'inline', ?, ?)",
                               arguments: [digest, format.ext, data.count])
                try db.execute(sql: "INSERT OR IGNORE INTO resource_data (hash, data) VALUES (?, ?)", arguments: [digest, data])
                hash = digest
            }
            // Link first: dropping the other formats must not release
            // content this choice is about to use.
            try Self.putLink(db, key: key, role: format.role, hash: hash, format: hash == nil ? nil : format.rawValue, source: source)
            let others = try String.fetchAll(db, sql: "SELECT role FROM external_resource_link WHERE owner_key = ? AND role LIKE 'lyrics.%' AND role <> ?",
                                             arguments: [key, format.role])
            for role in others { try Self.deleteLink(db, key: key, role: role) }
        }
    }

    /// Drops the artwork choice: playback goes back to automatic artwork.
    public func resetArtwork(key: String) async throws {
        try await pool.write { db in try Self.deleteLink(db, key: key, role: "artwork") }
    }

    /// Drops the lyrics choice, including a "no lyrics" choice.
    public func resetLyrics(key: String) async throws {
        try await pool.write { db in
            let roles = try String.fetchAll(db, sql: "SELECT role FROM external_resource_link WHERE owner_key = ? AND role LIKE 'lyrics.%'", arguments: [key])
            for role in roles { try Self.deleteLink(db, key: key, role: role) }
        }
    }

    private static func putLink(_ db: Database, key: String, role: String, hash: String?, format: String?, source: ValueSource) throws {
        let previous = try String.fetchOne(db, sql: "SELECT resource_hash FROM external_resource_link WHERE owner_key = ? AND role = ?", arguments: [key, role])
        var arguments: StatementArguments = [key, role, hash, format]
        arguments += provenanceArguments(source)
        try db.execute(sql: """
            INSERT INTO external_resource_link (owner_key, role, resource_hash, format, \(ValueSource.columns))
            VALUES (?, ?, ?, ?, \(ValueSource.placeholders))
            ON CONFLICT(owner_key, role) DO UPDATE SET resource_hash = excluded.resource_hash, format = excluded.format, \(provenanceUpdate)
            """, arguments: arguments)
        if let hash { try cancelCandidate(db, area: .artwork, hash: hash) }
        if let previous, previous != hash { try release(db, area: .artwork, hash: previous) }
    }

    private static func deleteLink(_ db: Database, key: String, role: String) throws {
        let previous = try String.fetchOne(db, sql: "SELECT resource_hash FROM external_resource_link WHERE owner_key = ? AND role = ?", arguments: [key, role])
        try db.execute(sql: "DELETE FROM external_resource_link WHERE owner_key = ? AND role = ?", arguments: [key, role])
        if let previous { try release(db, area: .artwork, hash: previous) }
    }

    // MARK: Motion artwork

    /// Motion artwork for an item key or an album identity
    /// (`albumIdentity(...)`); `nil` turns motion off there.
    public func setMotionArtwork(owner: String, variant: String, hash: String?, loopStartMs: Int64? = nil, loopDurationMs: Int64? = nil,
                                 source: ValueSource) async throws {
        try Self.requireUser(source)
        try await pool.write { db in
            if let hash, try Bool.fetchOne(db, sql: "SELECT 1 FROM motion_artwork WHERE hash = ?", arguments: [hash]) != true {
                throw CommandError.notFound(hash)
            }
            let previous = try String.fetchOne(db, sql: "SELECT motion_hash FROM external_motion_link WHERE owner_key = ? AND variant = ?",
                                               arguments: [owner, variant])
            var arguments: StatementArguments = [owner, variant, hash, hash == nil ? nil : loopStartMs, hash == nil ? nil : loopDurationMs]
            arguments += Self.provenanceArguments(source)
            try db.execute(sql: """
                INSERT INTO external_motion_link (owner_key, variant, motion_hash, loop_start_ms, loop_duration_ms, \(ValueSource.columns))
                VALUES (?, ?, ?, ?, ?, \(ValueSource.placeholders))
                ON CONFLICT(owner_key, variant) DO UPDATE SET motion_hash = excluded.motion_hash, loop_start_ms = excluded.loop_start_ms,
                  loop_duration_ms = excluded.loop_duration_ms, \(Self.provenanceUpdate)
                """, arguments: arguments)
            if let hash { try Self.cancelCandidate(db, area: .motion, hash: hash) }
            if let previous, previous != hash { try Self.release(db, area: .motion, hash: previous) }
        }
    }

    /// Drops motion choices for an owner (one variant, or all of them).
    public func resetMotionArtwork(owner: String, variant: String? = nil) async throws {
        try await pool.write { db in
            let rows = try Row.fetchAll(db, sql: "SELECT variant, motion_hash FROM external_motion_link WHERE owner_key = ? AND (? IS NULL OR variant = ?)",
                                        arguments: [owner, variant, variant])
            try db.execute(sql: "DELETE FROM external_motion_link WHERE owner_key = ? AND (? IS NULL OR variant = ?)", arguments: [owner, variant, variant])
            for row in rows { if let hash: String = row["motion_hash"] { try Self.release(db, area: .motion, hash: hash) } }
        }
    }

    // MARK: Reads

    public func selection(key: String) async throws -> ExternalSelection? {
        try await pool.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM external_item WHERE key = ?", arguments: [key]) else { return nil }
            let item = ExternalItem(key: row["key"], title: row["title"], artist: row["artist"], album: row["album"],
                                    durationMs: row["duration_ms"], lastSeenAt: row["last_seen_at"])
            var values: [String: ExternalValue] = [:]
            for value in try Row.fetchAll(db, sql: "SELECT * FROM external_value WHERE key = ?", arguments: [key]) {
                let field: String = value["field"]
                values[field] = ExternalValue(value: LibraryStore.fieldValue(field: field, value["value"]), provenance: RecordedSource(row: value))
            }
            let resources = try Row.fetchAll(db, sql: "SELECT * FROM external_resource_link WHERE owner_key = ? ORDER BY role", arguments: [key]).map {
                ResourceLink(role: $0["role"], hash: $0["resource_hash"], format: $0["format"], provenance: RecordedSource(row: $0))
            }
            return ExternalSelection(item: item, values: values, resources: resources, motion: try Self.motionLinks(db, owner: key))
        }
    }

    /// Motion choices for an item key or an album identity.
    public func motionLinks(owner: String) async throws -> [MotionLink] {
        try await pool.read { db in try Self.motionLinks(db, owner: owner) }
    }

    private static func motionLinks(_ db: Database, owner: String) throws -> [MotionLink] {
        try Row.fetchAll(db, sql: "SELECT * FROM external_motion_link WHERE owner_key = ? ORDER BY variant", arguments: [owner]).map {
            MotionLink(variant: $0["variant"], hash: $0["motion_hash"], loopStartMs: $0["loop_start_ms"],
                       loopDurationMs: $0["loop_duration_ms"], provenance: RecordedSource(row: $0))
        }
    }

    /// The user's lyrics text for an item; nil when none or cleared.
    public func lyrics(key: String) async throws -> Lyrics? {
        try await pool.read { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT l.*, d.data FROM external_resource_link l JOIN resource_data d ON d.hash = l.resource_hash
                WHERE l.owner_key = ? AND l.role LIKE 'lyrics.%'
                """, arguments: [key]),
                  let format = LyricsFormat(rawValue: String((row["role"] as String).dropFirst("lyrics.".count))) else { return nil }
            return Lyrics(format: format, text: String(decoding: row["data"] as Data, as: UTF8.self), provenance: RecordedSource(row: row))
        }
    }

    public func artworkFileURL(hash: String) throws -> URL? {
        try pool.read { db in try String.fetchOne(db, sql: "SELECT ext FROM resource WHERE hash = ? AND storage = 'file'", arguments: [hash]) }
            .map { artwork.url(hash: hash, ext: $0) }
    }

    public func motionFileURL(hash: String) throws -> URL? {
        try pool.read { db in try String.fetchOne(db, sql: "SELECT ext FROM motion_artwork WHERE hash = ?", arguments: [hash]) }
            .map { motion.url(hash: hash, ext: $0) }
    }

    // MARK: GC

    static func linkCount(_ db: Database, area: LibraryStore.Area, hash: String) throws -> Int {
        try Int.fetchOne(db, sql: area == .artwork
                         ? "SELECT count(*) FROM external_resource_link WHERE resource_hash = ?"
                         : "SELECT count(*) FROM external_motion_link WHERE motion_hash = ?", arguments: [hash]) ?? 0
    }

    static func cancelCandidate(_ db: Database, area: LibraryStore.Area, hash: String) throws {
        try db.execute(sql: "DELETE FROM file_gc WHERE area = ? AND hash = ? AND state = 'waiting'", arguments: [area.rawValue, hash])
    }

    /// Content no choice points at: inline lyrics go now, files wait for GC.
    static func release(_ db: Database, area: LibraryStore.Area, hash: String, now: Int64 = LibraryStore.nowMs()) throws {
        guard try linkCount(db, area: area, hash: hash) == 0 else { return }
        if area == .artwork {
            guard let row = try Row.fetchOne(db, sql: "SELECT storage, ext, byte_size FROM resource WHERE hash = ?", arguments: [hash]) else { return }
            if (row["storage"] as String) == "inline" {
                try db.execute(sql: "DELETE FROM resource WHERE hash = ?", arguments: [hash])
                return
            }
            try queue(db, area: area, hash: hash, ext: row["ext"] ?? "", size: row["byte_size"], now: now)
        } else {
            guard let row = try Row.fetchOne(db, sql: "SELECT ext, byte_size FROM motion_artwork WHERE hash = ?", arguments: [hash]) else { return }
            try queue(db, area: area, hash: hash, ext: row["ext"], size: row["byte_size"], now: now)
        }
    }

    private static func queue(_ db: Database, area: LibraryStore.Area, hash: String, ext: String, size: Int64, now: Int64) throws {
        try db.execute(sql: """
            INSERT INTO file_gc (area, hash, ext, byte_size, not_before) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(area, hash) DO UPDATE SET not_before = excluded.not_before WHERE state = 'waiting'
            """, arguments: [area.rawValue, hash, ext, size, now + gcGraceMs])
    }

    private func durableWrite<T: Sendable>(_ body: @Sendable (Database) throws -> T) throws -> T {
        try pool.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA synchronous = FULL; PRAGMA fullfsync = ON")
            defer { try? db.execute(sql: "PRAGMA synchronous = NORMAL; PRAGMA fullfsync = OFF") }
            var result: T?
            try db.inTransaction(.immediate) {
                result = try body(db)
                return .commit
            }
            return result!
        }
    }

    private func area(_ area: LibraryStore.Area) -> HashFileArea { area == .artwork ? artwork : motion }

    /// Deletes due candidates: linked again → cancelled; in use → later;
    /// otherwise the row goes under a durable intent, then the file after
    /// a size and hash check (a mismatch is quarantined, not deleted).
    public func collectGarbage(now: Int64 = LibraryStore.nowMs(), inUse: InUseRegistry = InUseRegistry()) throws -> GCReport {
        var report = GCReport()
        let candidates = try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM file_gc WHERE state IN ('waiting','deleting')")
        }
        for candidate in candidates {
            guard let area = LibraryStore.Area(rawValue: candidate["area"]) else { continue }
            let hash: String = candidate["hash"], ext: String = candidate["ext"], size: Int64 = candidate["byte_size"]
            let state: String = candidate["state"]
            let key: StatementArguments = [area.rawValue, hash]
            if state == "waiting", (candidate["not_before"] as Int64) > now { report.notDue += 1; continue }
            if try pool.read({ db in try Self.linkCount(db, area: area, hash: hash) }) > 0 {
                try pool.write { db in try db.execute(sql: "DELETE FROM file_gc WHERE area = ? AND hash = ?", arguments: key) }
                report.cancelledReferenced.append(hash); continue
            }
            if inUse.contains(hash) {
                try pool.write { db in try db.execute(sql: "UPDATE file_gc SET not_before = ? WHERE area = ? AND hash = ?", arguments: [now + 600_000] + key) }
                report.heldInUse.append(hash); continue
            }
            if state != "deleting" {
                let linked = try durableWrite { db -> Bool in
                    guard try Self.linkCount(db, area: area, hash: hash) == 0 else {
                        try db.execute(sql: "DELETE FROM file_gc WHERE area = ? AND hash = ?", arguments: key)
                        return true
                    }
                    try db.execute(sql: area == .artwork ? "DELETE FROM resource WHERE hash = ?" : "DELETE FROM motion_artwork WHERE hash = ?", arguments: [hash])
                    try db.execute(sql: "UPDATE file_gc SET state = 'deleting' WHERE area = ? AND hash = ?", arguments: key)
                    return false
                }
                if linked { report.cancelledReferenced.append(hash); continue }
            }
            // Stored again after the intent (its row is back): keep the file.
            let restored = try pool.read { db in
                try Bool.fetchOne(db, sql: area == .artwork ? "SELECT 1 FROM resource WHERE hash = ?" : "SELECT 1 FROM motion_artwork WHERE hash = ?",
                                  arguments: [hash]) == true
            }
            if restored {
                try pool.write { db in try db.execute(sql: "DELETE FROM file_gc WHERE area = ? AND hash = ?", arguments: key) }
                report.cancelledReferenced.append(hash); continue
            }
            let file = self.area(area).url(hash: hash, ext: ext)
            if FileManager.default.fileExists(atPath: file.path) {
                let actual = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? -1
                guard actual == size, self.area(area).verify(hash: hash, ext: ext) else {
                    try pool.write { db in
                        try db.execute(sql: "UPDATE file_gc SET state = 'quarantined', last_error = 'identity mismatch' WHERE area = ? AND hash = ?", arguments: key)
                    }
                    report.identityMismatch.append(hash); continue
                }
                try FileManager.default.removeItem(at: file)
                report.freedBytes += size
            }
            try pool.write { db in try db.execute(sql: "DELETE FROM file_gc WHERE area = ? AND hash = ?", arguments: key) }
            report.deleted.append(hash)
        }
        return report
    }

    /// Queues files with no row or no link (a crash between file and row).
    /// Returns how many were queued.
    @discardableResult
    public func scanOrphans(now: Int64 = LibraryStore.nowMs()) throws -> Int {
        var queued = 0
        let fm = FileManager.default
        for kind in [LibraryStore.Area.artwork, .motion] {
            let root = area(kind).root
            guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { continue }
            for case let file as URL in enumerator {
                guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                let hash = file.deletingPathExtension().lastPathComponent, ext = file.pathExtension
                let size = Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                queued += try pool.write { db -> Int in
                    guard try Self.linkCount(db, area: kind, hash: hash) == 0,
                          try Bool.fetchOne(db, sql: "SELECT 1 FROM file_gc WHERE area = ? AND hash = ?", arguments: [kind.rawValue, hash]) != true
                    else { return 0 }
                    try Self.queue(db, area: kind, hash: hash, ext: ext, size: size, now: now)
                    return 1
                }
            }
        }
        return queued
    }
}

/// Automatic matches for external playback (D8): a plain cache under
/// `Caches/<bundle>/ExternalPlayback/` the system or the user may clear.
/// Nothing in it is a user choice, so clearing it loses nothing.
public struct ExternalPlaybackCache: Sendable {
    public let rootURL: URL

    public init(bundleIdentifier: String, cachesURL: URL? = nil) {
        let caches = cachesURL ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        rootURL = caches.appendingPathComponent(bundleIdentifier, isDirectory: true)
            .appendingPathComponent("ExternalPlayback", isDirectory: true)
    }

    /// A file in the cache; creates the folder on first use.
    public func url(for name: String) throws -> URL {
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        return rootURL.appendingPathComponent(name)
    }

    public func byteSize() -> Int64 {
        guard let enumerator = FileManager.default.enumerator(at: rootURL, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in enumerator { total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return total
    }

    public func clear() throws {
        guard FileManager.default.fileExists(atPath: rootURL.path) else { return }
        try FileManager.default.removeItem(at: rootURL)
    }
}
