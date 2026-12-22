import Foundation
import GRDB

/// What the user corrected about a song played from another app, as the
/// editor saves it: one value, one transaction.
public struct ExternalOverride: Sendable, Equatable {
    public var title: String?
    public var artist: String?
    public var album: String?
    /// nil: no decision; empty: the user wants no lyrics.
    public var lyrics: String?
    /// The provider the lyrics came from; nil when typed or imported.
    public var lyricsProvider: String?
    public var lyricsTimeOffsetMs: Double?
    /// Unix milliseconds.
    public var updatedAt: Int64

    public init(title: String? = nil, artist: String? = nil, album: String? = nil, lyrics: String? = nil, lyricsProvider: String? = nil,
                lyricsTimeOffsetMs: Double? = nil, updatedAt: Int64) {
        self.title = title
        self.artist = artist
        self.album = album
        self.lyrics = lyrics
        self.lyricsProvider = lyricsProvider
        self.lyricsTimeOffsetMs = lyricsTimeOffsetMs
        self.updatedAt = updatedAt
    }

    private static func text(_ value: String?) -> String? {
        let value = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }

    /// Rows of `external_value`.
    var values: [(field: String, value: DBValue)] {
        var result: [(field: String, value: DBValue)] = [("title", title), ("artist", artist), ("album", album)]
            .compactMap { field, value in Self.text(value).map { (field, $0) } }
        if let lyricsTimeOffsetMs { result.append(("lyricsTimeOffsetMs", Int64(lyricsTimeOffsetMs.rounded()))) }
        return result
    }

    var isEmpty: Bool { values.isEmpty && lyrics == nil }

    var lyricsProvenance: Provenance {
        Provenance(origin: lyricsProvider == nil ? "user" : "network", selectedBy: "user", provider: lyricsProvider ?? "", recordedAt: updatedAt)
    }
}

/// Synchronous forms for the player, which reads its choices on every song
/// change and saves one edit at a time.
extension GlobalStore {
    // MARK: Overrides and artwork

    public func overrides() throws -> [String: ExternalOverride] {
        try pool.read { db in
            var result: [String: ExternalOverride] = [:]
            func change(_ key: String, _ at: Int64?, _ body: (inout ExternalOverride) -> Void) {
                var item = result[key] ?? ExternalOverride(updatedAt: 0)
                body(&item)
                item.updatedAt = max(item.updatedAt, at ?? 0)
                result[key] = item
            }
            for row in try Row.fetchAll(db, sql: "SELECT key, field, value, recorded_at FROM external_value WHERE value IS NOT NULL") {
                change(row["key"], row["recorded_at"]) { item in
                    switch row["field"] as String {
                    case "title": item.title = row["value"]
                    case "artist": item.artist = row["value"]
                    case "album": item.album = row["value"]
                    case "lyricsTimeOffsetMs": item.lyricsTimeOffsetMs = row["value"]
                    default: break
                    }
                }
            }
            for row in try Row.fetchAll(db, sql: """
                SELECT l.owner_key, l.provider, l.recorded_at, d.data FROM external_resource_link l
                LEFT JOIN resource_data d ON d.hash = l.resource_hash WHERE l.role LIKE 'lyrics.%'
                """) {
                change(row["owner_key"], row["recorded_at"]) { item in
                    item.lyrics = (row["data"] as Data?).map { String(decoding: $0, as: UTF8.self) } ?? ""
                    let provider: String = row["provider"]
                    item.lyricsProvider = provider.isEmpty ? nil : provider
                }
            }
            return result
        }
    }

    /// Item key → the picture the user chose.
    public func artworkChoices() throws -> [String: URL] {
        try pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT l.owner_key, r.hash, r.ext FROM external_resource_link l JOIN resource r ON r.hash = l.resource_hash
                WHERE l.role = 'artwork' AND r.storage = 'file'
                """).reduce(into: [:]) { $0[$1["owner_key"]] = artwork.url(hash: $1["hash"], ext: $1["ext"]) }
        }
    }

    /// Replaces the item's override; an empty one takes it back.
    public func saveOverride(_ override: ExternalOverride, for item: ExternalItem) throws {
        try pool.write { db in
            try Self.forgetOverride(db, key: item.key)
            if !override.isEmpty {
                var ops = Ops()
                Self.add(item, to: &ops)
                Self.add(override, key: item.key, to: &ops)
                try ops.apply(db)
            }
            try Self.dropIfUnused(db, key: item.key)
        }
    }

    @discardableResult
    public func chooseArtwork(_ data: Data, ext: String, for item: ExternalItem, at: Int64 = LibraryStore.nowMs()) throws -> URL {
        let hash = try storeArtwork(data: data, ext: ext)
        try pool.write { db in
            var ops = Ops()
            Self.add(item, to: &ops)
            try ops.apply(db)
            try Self.putLink(db, key: item.key, role: "artwork", hash: hash, format: nil, source: .userFile(path: nil, at: at))
        }
        guard let url = try artworkFileURL(hash: hash) else { throw CommandError.notFound(hash) }
        return url
    }

    /// Takes back everything the user chose for an item.
    public func forget(_ key: String) throws {
        try pool.write { db in try Self.remove(db, key: key) }
    }

    /// Overrides older versions kept elsewhere; the newer choice for a key stays.
    public func importOverrides(_ overrides: [String: ExternalOverride]) throws {
        var ops = Ops()
        for (key, override) in overrides where !override.isEmpty {
            Self.add(ExternalItem(key: key, lastSeenAt: override.updatedAt), to: &ops)
            Self.add(override, key: key, to: &ops)
        }
        try pool.write { [ops] db in try ops.apply(db) }
    }

    static func add(_ item: ExternalItem, to ops: inout Ops) {
        ops.add("""
            INSERT INTO external_item (key, title, artist, album, duration_ms, last_seen_at) VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(key) DO UPDATE SET
              title = coalesce(excluded.title, title), artist = coalesce(excluded.artist, artist),
              album = coalesce(excluded.album, album), duration_ms = coalesce(excluded.duration_ms, duration_ms),
              last_seen_at = max(coalesce(excluded.last_seen_at, 0), coalesce(last_seen_at, 0))
            """, [item.key, item.title, item.artist, item.album, item.durationMs, item.lastSeenAt])
    }

    private static func add(_ override: ExternalOverride, key: String, to ops: inout Ops) {
        for (field, value) in override.values {
            ops.add(upsert("external_value", keys: ["key", "field"], columns: ["value"]),
                    [key, field, value] + Provenance.user(at: override.updatedAt, raw: nil).values)
        }
        if let lyrics = override.lyrics { addLyrics(lyrics, key: key, override.lyricsProvenance, to: &ops) }
    }

    /// Newer choice wins when several places hold one for the same key.
    static func upsert(_ table: String, keys: [String], columns: [String]) -> String {
        let provenance = Provenance.columns.components(separatedBy: ", ")
        let all = keys + columns + provenance
        let updates = (columns + provenance).map { "\($0) = excluded.\($0)" }.joined(separator: ", ")
        return """
            INSERT INTO \(table) (\(all.joined(separator: ", "))) VALUES (\(Array(repeating: "?", count: all.count).joined(separator: ", ")))
            ON CONFLICT(\(keys.joined(separator: ", "))) DO UPDATE SET \(updates)
            WHERE coalesce(excluded.recorded_at, 0) >= coalesce(\(table).recorded_at, 0)
            """
    }

    static func addLyrics(_ text: String?, key: String, _ provenance: Provenance, to ops: inout Ops) {
        var hash: String?
        if let text, !text.isEmpty {
            let data = Data(text.utf8)
            let digest = HashFileArea.sha256(data)
            ops.add("INSERT OR IGNORE INTO resource (hash, kind, storage, ext, byte_size) VALUES (?, 'lyrics', 'inline', 'ttml', ?)", [digest, data.count])
            ops.add("INSERT OR IGNORE INTO resource_data (hash, data) VALUES (?, ?)", [digest, data])
            hash = digest
        }
        // nil hash = the user cleared the lyrics on purpose.
        ops.add(upsert("external_resource_link", keys: ["owner_key", "role"], columns: ["resource_hash", "format"]),
                [key, "lyrics.ttml", hash, hash == nil ? nil : "ttml"] + provenance.values)
    }

    private static func forgetOverride(_ db: Database, key: String) throws {
        try db.execute(sql: "DELETE FROM external_value WHERE key = ?", arguments: [key])
        for role in try String.fetchAll(db, sql: "SELECT role FROM external_resource_link WHERE owner_key = ? AND role LIKE 'lyrics.%'", arguments: [key]) {
            try deleteLink(db, key: key, role: role)
        }
    }

    private static func dropIfUnused(_ db: Database, key: String) throws {
        try db.execute(sql: """
            DELETE FROM external_item WHERE key = ?1
              AND NOT EXISTS (SELECT 1 FROM external_value WHERE key = ?1)
              AND NOT EXISTS (SELECT 1 FROM external_resource_link WHERE owner_key = ?1)
              AND NOT EXISTS (SELECT 1 FROM external_motion_link WHERE owner_key = ?1)
            """, arguments: [key])
    }

    // MARK: Motion artwork

    /// The user's choice for an item key or an album identity; no assets
    /// means "none here", nil means no choice was made.
    public func motionChoice(owner: String) throws -> [EnrichmentMotion.Asset]? {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT l.*, m.ext, m.width, m.height, m.duration_ms FROM external_motion_link l
                LEFT JOIN motion_artwork m ON m.hash = l.motion_hash WHERE l.owner_key = ? ORDER BY l.variant
                """, arguments: [owner])
            guard !rows.isEmpty else { return nil }
            return rows.compactMap { row in
                guard let hash: String = row["motion_hash"], let ext: String = row["ext"] else { return nil }
                return EnrichmentMotion.Asset(
                    variant: row["variant"], hash: hash, url: motion.url(hash: hash, ext: ext), width: row["width"], height: row["height"],
                    durationMs: row["duration_ms"], loopStartMs: row["loop_start_ms"], loopDurationMs: row["loop_duration_ms"],
                    provenance: RecordedSource(row: row))
            }
        }
    }

    /// `Motion/…` below the store's folder.
    public func motionFileURL(relativePath: String) -> URL? {
        guard relativePath.hasPrefix("Motion/"), !relativePath.split(separator: "/").contains("..") else { return nil }
        return rootURL.appendingPathComponent(relativePath)
    }

    /// Both shapes at once; one that is not given is "none".
    public func chooseMotion(owner: String, _ links: [MotionLinkWrite], source: ValueSource) throws {
        try Self.requireUser(source)
        try pool.write { db in
            for variant in LibraryStore.motionVariants {
                let link = links.first { $0.variant == variant } ?? MotionLinkWrite(variant: variant, hash: nil)
                var source = source
                if let url = link.sourceURL { source.sourceURL = url }
                try Self.putMotion(db, owner: owner, link, source: source)
            }
        }
    }

    public func resetMotion(owner: String) throws {
        try pool.write { db in try Self.deleteMotion(db, owner: owner, variant: nil) }
    }
}
