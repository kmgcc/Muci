import Foundation
import GRDB

/// Who a resource link belongs to (design §3.3 `resource_link`).
public enum ResourceOwner: Sendable, Hashable {
    case track(String), album(String), artist(String), playlist(String)

    var type: String {
        switch self {
        case .track: "track"
        case .album: "album"
        case .artist: "artist"
        case .playlist: "playlist"
        }
    }

    public var id: String {
        switch self {
        case .track(let id), .album(let id), .artist(let id), .playlist(let id): id
        }
    }
}

public enum LyricsFormat: String, Sendable, CaseIterable {
    case ttml, lrc, text

    var role: String { "lyrics.\(rawValue)" }
    var ext: String { self == .text ? "txt" : rawValue }
}

/// A link's source columns as stored (design §5.5). Migrated links may
/// carry `legacy` or `unknown`, which `ValueSource` does not offer.
public struct RecordedSource: Sendable, Equatable {
    public var origin: String
    public var userSelected: Bool
    public var provider: String
    public var providerItemID: String?
    public var sourceURL: String?
    public var confidence: Double?
    public var matchKind: String?
    public var recordedAt: Int64?
    public var rawSource: String?

    init(origin: String, userSelected: Bool, provider: String = "", recordedAt: Int64? = nil) {
        self.origin = origin
        self.userSelected = userSelected
        self.provider = provider
        self.recordedAt = recordedAt
    }

    init(row: Row) {
        origin = row["origin"]
        userSelected = (row["selected_by"] as String) == "user"
        provider = row["provider"]
        providerItemID = row["provider_item_id"]
        sourceURL = row["source_url"]
        confidence = row["confidence"]
        matchKind = row["match_kind"]
        recordedAt = row["recorded_at"]
        rawSource = row["raw_source"]
    }
}

public struct ResourceLink: Sendable, Equatable {
    public var role: String
    /// nil: the user chose "none" (design §3.3).
    public var hash: String?
    public var format: String?
    public var provenance: RecordedSource
}

public struct MotionLink: Sendable, Equatable {
    public var variant: String
    /// nil: the user turned motion artwork off here.
    public var hash: String?
    public var loopStartMs: Int64?
    public var loopDurationMs: Int64?
    public var provenance: RecordedSource
}

/// One variant as a command writes it.
public struct MotionLinkWrite: Sendable, Equatable {
    public var variant: String
    public var hash: String?
    public var loopStartMs: Int64?
    public var loopDurationMs: Int64?
    /// Where this variant came from; nil: as the command's source says.
    public var sourceURL: String?

    public init(variant: String, hash: String?, loopStartMs: Int64? = nil, loopDurationMs: Int64? = nil, sourceURL: String? = nil) {
        self.variant = variant
        self.hash = hash
        self.loopStartMs = loopStartMs
        self.loopDurationMs = loopDurationMs
        self.sourceURL = sourceURL
    }
}

public struct Lyrics: Sendable, Equatable {
    public var format: LyricsFormat
    public var text: String
    public var provenance: RecordedSource
}

/// Artwork, lyrics and motion artwork (design §5.1, §5.5, §6, §7).
///
/// Content is stored first (`storeArtwork…`, `storeMotionFile`: files by
/// hash, §7.2 order), then a command links it. Each link records where it
/// came from; a user link locks the slot, so automatic writes skip it.
/// A link left with no content row user is released in the same
/// transaction: files go to the 24-hour GC, inline lyrics are deleted.
extension LibraryStore {
    // MARK: Storing content

    /// Artwork bytes (embedded or downloaded) into `Artwork/`.
    public func storeArtwork(data: Data, ext: String, originalFileName: String? = nil) throws -> String {
        let ext = Self.normalizedExt(ext, fallback: "img")
        return try storeAreaFile(.artwork, name: originalFileName ?? "data") {
            let hash = try self.artwork.store(data, ext: ext)
            return (hash, Int64(data.count))
        } rows: { db, hash, size in
            let pixels = ImageProbe.size(of: self.artwork.url(hash: hash, ext: ext))
            try db.execute(sql: """
                INSERT OR IGNORE INTO resource (hash, kind, storage, ext, mime, byte_size, original_file_name, width, height)
                VALUES (?, 'image', 'file', ?, ?, ?, ?, ?, ?)
                """, arguments: [hash, ext, ImageProbe.mime(ext: ext), size, originalFileName, pixels?.0, pixels?.1])
        }
    }

    /// An image file the user picked, cloned or copied into `Artwork/`.
    public func storeArtworkFile(at file: URL) throws -> String {
        let ext = Self.normalizedExt(file.pathExtension, fallback: "img")
        return try storeAreaFile(.artwork, name: file.lastPathComponent) {
            let stored = try self.artwork.storeFile(at: file, ext: ext)
            return (stored.hash, stored.byteSize)
        } rows: { db, hash, size in
            let pixels = ImageProbe.size(of: self.artwork.url(hash: hash, ext: ext))
            try db.execute(sql: """
                INSERT OR IGNORE INTO resource (hash, kind, storage, ext, mime, byte_size, original_file_name, width, height)
                VALUES (?, 'image', 'file', ?, ?, ?, ?, ?, ?)
                """, arguments: [hash, ext, ImageProbe.mime(ext: ext), size, file.lastPathComponent, pixels?.0, pixels?.1])
        }
    }

    /// A motion artwork video into `Motion/`.
    public func storeMotionFile(at file: URL, width: Int? = nil, height: Int? = nil, durationMs: Int64? = nil) throws -> String {
        let ext = Self.normalizedExt(file.pathExtension, fallback: "mp4")
        return try storeAreaFile(.motion, name: file.lastPathComponent) {
            let stored = try self.motion.storeFile(at: file, ext: ext)
            return (stored.hash, stored.byteSize)
        } rows: { db, hash, size in
            try db.execute(sql: """
                INSERT OR IGNORE INTO motion_artwork (hash, ext, byte_size, width, height, duration_ms, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)
                """, arguments: [hash, ext, size, width, height, durationMs, Self.nowMs()])
        }
    }

    /// §7.2: intent, file into place, then rows.
    private func storeAreaFile(_ area: Area, name: String, write: () throws -> (String, Int64),
                               rows: @escaping @Sendable (Database, String, Int64) throws -> Void) throws -> String {
        let operation = UUID().uuidString
        let payload = String(decoding: try JSONEncoder().encode(["area": area.rawValue, "source": name]), as: UTF8.self)
        try pool.write { db in
            try db.execute(sql: "INSERT INTO pending_file_operation (id, kind, state, payload, created_at) VALUES (?, 'asset_file_write', 'prepared', ?, ?)",
                           arguments: [operation, payload, Self.nowMs()])
        }
        let (hash, size) = try write()
        try pool.write { db in
            try rows(db, hash, size)
            try db.execute(sql: "DELETE FROM pending_file_operation WHERE id = ?", arguments: [operation])
            // Until a command links it, stored content is a GC candidate: a
            // refused or abandoned link does not leave it behind for good.
            if try Self.linkCount(db, area: area, hash: hash) == 0 {
                let ext: String = try String.fetchOne(db, sql: area == .artwork ? "SELECT ext FROM resource WHERE hash = ?" : "SELECT ext FROM motion_artwork WHERE hash = ?",
                                                      arguments: [hash]) ?? ""
                try Self.queueCandidate(db, area: area, hash: hash, ext: ext, size: size, now: Self.nowMs())
            }
        }
        return hash
    }

    static func normalizedExt(_ ext: String, fallback: String) -> String {
        let ext = ext.lowercased().filter { $0.isLetter || $0.isNumber }
        return ext.isEmpty ? fallback : ext
    }

    // MARK: Artwork

    /// Points the owner's artwork at `hash`. `nil` from the user means "no
    /// artwork" (kept, locks the slot); `nil` from an automatic source
    /// removes that source's link. An embedded cover replaced by another
    /// one is kept as `artwork.embedded` so it can come back (§5.1).
    /// Playlists use `playlist.generated` for generated covers and
    /// `playlist.custom` otherwise.
    @discardableResult
    public func setArtwork(_ owner: ResourceOwner, hash: String?, source: ValueSource) async throws -> LibraryChangeBatch? {
        try source.validate()
        return try await perform { db, context in
            try self.putArtwork(db, owner, hash: hash, source: source, context: &context)
        }
    }

    /// `setArtwork`'s body, for commands that change artwork with other things.
    func putArtwork(_ db: Database, _ owner: ResourceOwner, hash: String?, source: ValueSource, context: inout CommandContext) throws {
        try requireOwner(db, owner)
        if let hash, try Bool.fetchOne(db, sql: "SELECT 1 FROM resource WHERE hash = ? AND kind = 'image'", arguments: [hash]) != true {
            throw CommandError.notFound(hash)
        }
        let role: String
        if case .playlist = owner { role = source.origin == .generated ? "playlist.generated" : "playlist.custom" } else { role = "artwork" }
        guard try putResourceLink(db, owner, role: role, hash: hash, format: nil, source: source,
                                  keepEmbedded: role == "artwork", now: context.now) else { return }
        try ownerChanged(db, owner, context: &context)
        try Self.entryArtworkChanged(db, owner, context: context)
    }

    /// Drops the current artwork choice; an embedded cover kept aside
    /// comes back as the automatic choice.
    @discardableResult
    public func resetArtwork(_ owner: ResourceOwner) async throws -> LibraryChangeBatch? {
        try await perform { db, context in
            let roles = owner.type == "playlist" ? "('playlist.custom')" : "('artwork')"
            let old = try String.fetchAll(db, sql: "DELETE FROM resource_link WHERE owner_type = ? AND owner_id = ? AND role IN \(roles) RETURNING coalesce(resource_hash, '')",
                                          arguments: [owner.type, owner.id])
            guard !old.isEmpty else { return }
            try db.execute(sql: "UPDATE resource_link SET role = 'artwork' WHERE owner_type = ? AND owner_id = ? AND role = 'artwork.embedded'",
                           arguments: [owner.type, owner.id])
            for hash in old where !hash.isEmpty { try Self.releaseResource(db, hash, now: context.now) }
            try self.ownerChanged(db, owner, context: &context)
            try Self.entryArtworkChanged(db, owner, context: context)
        }
    }

    // MARK: Lyrics

    /// Stores lyrics inline and links them under their format. `nil` from
    /// the user means "no lyrics": automatic lyrics are then refused for
    /// this track until the user adds or resets lyrics.
    @discardableResult
    public func setLyrics(_ trackID: String, format: LyricsFormat, text: String?, source: ValueSource) async throws -> LibraryChangeBatch? {
        try source.validate()
        return try await perform { db, context in
            try self.putLyrics(db, trackID, format: format, text: text, source: source, context: &context)
        }
    }

    /// `setLyrics`'s body. Nothing changed: the caller's transaction rolls
    /// back, new rows included.
    func putLyrics(_ db: Database, _ trackID: String, format: LyricsFormat, text: String?, source: ValueSource,
                   context: inout CommandContext) throws {
        let owner = ResourceOwner.track(trackID)
        try requireOwner(db, owner)
        let clearedByUser = try Bool.fetchOne(db, sql: """
            SELECT 1 FROM resource_link WHERE owner_type = 'track' AND owner_id = ? AND role LIKE 'lyrics.%'
              AND resource_hash IS NULL AND selected_by = 'user'
            """, arguments: [trackID]) == true
        if clearedByUser, !source.userSelected { return }
        var hash: String?
        if let text {
            let data = Data(text.utf8)
            let digest = HashFileArea.sha256(data)
            try db.execute(sql: "INSERT OR IGNORE INTO resource (hash, kind, storage, ext, byte_size) VALUES (?, 'lyrics', 'inline', ?, ?)",
                           arguments: [digest, format.ext, data.count])
            try db.execute(sql: "INSERT OR IGNORE INTO resource_data (hash, data) VALUES (?, ?)", arguments: [digest, data])
            hash = digest
        }
        var changed = try putResourceLink(db, owner, role: format.role, hash: hash, format: format.rawValue, source: source,
                                          keepEmbedded: false, now: context.now)
        if hash != nil, source.userSelected, clearedByUser {
            try db.execute(sql: """
                DELETE FROM resource_link WHERE owner_type = 'track' AND owner_id = ? AND role LIKE 'lyrics.%' AND role != ?
                  AND resource_hash IS NULL AND selected_by = 'user'
                """, arguments: [trackID, format.role])
            changed = changed || db.changesCount > 0
        }
        guard changed else { return }
        try ownerChanged(db, owner, context: &context)
        try context.searchTextChanged(db, tracks: [trackID])
    }

    /// Removes the user's lyrics choices (texts and "no lyrics").
    @discardableResult
    public func resetLyrics(_ trackID: String) async throws -> LibraryChangeBatch? {
        try await perform { db, context in
            let old = try String.fetchAll(db, sql: """
                DELETE FROM resource_link WHERE owner_type = 'track' AND owner_id = ? AND role LIKE 'lyrics.%' AND selected_by = 'user'
                RETURNING coalesce(resource_hash, '')
                """, arguments: [trackID])
            guard !old.isEmpty else { return }
            for hash in old where !hash.isEmpty { try Self.releaseResource(db, hash, now: context.now) }
            try self.ownerChanged(db, .track(trackID), context: &context)
            try context.searchTextChanged(db, tracks: [trackID])
        }
    }

    // MARK: Motion artwork

    /// Links motion artwork for a track or album. `nil` from the user turns
    /// motion artwork off for this variant (design §3.3 `motion_link`).
    @discardableResult
    public func setMotionArtwork(_ owner: ResourceOwner, variant: String, hash: String?, loopStartMs: Int64? = nil,
                                 loopDurationMs: Int64? = nil, source: ValueSource) async throws -> LibraryChangeBatch? {
        try source.validate()
        guard owner.type == "track" || owner.type == "album" else { throw CommandError.invalid("motion artwork belongs to a track or an album") }
        return try await perform { db, context in
            try self.requireOwner(db, owner)
            let link = MotionLinkWrite(variant: variant, hash: hash, loopStartMs: loopStartMs, loopDurationMs: loopDurationMs)
            if try self.putMotion(db, owner, link, source: source, context: context) { try self.ownerChanged(db, owner, context: &context) }
        }
    }

    /// The user's choice for an owner, every variant at once: a variant not
    /// in `links` is turned off, so a track's own video never mixes with
    /// the album's. Empty: no motion artwork here.
    @discardableResult
    public func chooseMotionArtwork(_ owner: ResourceOwner, _ links: [MotionLinkWrite], source: ValueSource) async throws -> LibraryChangeBatch? {
        try source.validate()
        guard source.userSelected else { throw CommandError.invalid("a motion artwork choice is the user's") }
        guard owner.type == "track" || owner.type == "album" else { throw CommandError.invalid("motion artwork belongs to a track or an album") }
        return try await perform { db, context in
            try self.requireOwner(db, owner)
            var changed = false
            for variant in Self.motionVariants {
                let link = links.first { $0.variant == variant } ?? MotionLinkWrite(variant: variant, hash: nil)
                changed = try self.putMotion(db, owner, link, source: source, context: context) || changed
            }
            if changed { try self.ownerChanged(db, owner, context: &context) }
        }
    }

    /// Hands the owner back to automatic artwork: its links go.
    @discardableResult
    public func resetMotionArtwork(_ owner: ResourceOwner) async throws -> LibraryChangeBatch? {
        try await perform { db, context in
            let old = try Row.fetchAll(db, sql: "DELETE FROM motion_link WHERE owner_type = ? AND owner_id = ? RETURNING motion_hash",
                                       arguments: [owner.type, owner.id])
            guard !old.isEmpty else { return }
            for hash in Set(old.compactMap { $0["motion_hash"] as String? }) { try Self.releaseIfUnreferenced(db, area: .motion, hash: hash, now: context.now) }
            try self.ownerChanged(db, owner, context: &context)
        }
    }

    static let motionVariants = ["square", "tall"]

    /// Returns whether the link changed.
    private func putMotion(_ db: Database, _ owner: ResourceOwner, _ link: MotionLinkWrite, source: ValueSource, context: CommandContext) throws -> Bool {
        let (variant, hash) = (link.variant, link.hash)
        var source = source
        if let url = link.sourceURL { source.sourceURL = url }
        if let hash, try Bool.fetchOne(db, sql: "SELECT 1 FROM motion_artwork WHERE hash = ?", arguments: [hash]) != true {
            throw CommandError.notFound(hash)
        }
        let current = try Row.fetchOne(db, sql: "SELECT * FROM motion_link WHERE owner_type = ? AND owner_id = ? AND variant = ?",
                                       arguments: [owner.type, owner.id, variant])
        if let current, !source.userSelected, (current["selected_by"] as String) == "user" { return false }
        let oldHash: String? = current?["motion_hash"]
        if hash == nil, !source.userSelected {
            guard current != nil else { return false }
            try db.execute(sql: "DELETE FROM motion_link WHERE owner_type = ? AND owner_id = ? AND variant = ?", arguments: [owner.type, owner.id, variant])
        } else {
            if let current, oldHash == hash, current["loop_start_ms"] as Int64? == link.loopStartMs,
               current["loop_duration_ms"] as Int64? == link.loopDurationMs, Self.sameSource(current, source) { return false }
            try db.execute(sql: """
                INSERT OR REPLACE INTO motion_link (owner_type, owner_id, variant, motion_hash, loop_start_ms, loop_duration_ms, \(ValueSource.columns))
                VALUES (?, ?, ?, ?, ?, ?, \(ValueSource.placeholders))
                """, arguments: StatementArguments([owner.type, owner.id, variant, hash, link.loopStartMs, link.loopDurationMs] + source.arguments))
            if let hash { try Self.cancelCandidate(db, hash) }
        }
        if let oldHash, oldHash != hash { try Self.releaseIfUnreferenced(db, area: .motion, hash: oldHash, now: context.now) }
        return true
    }

    // MARK: Shared rules

    func requireOwner(_ db: Database, _ owner: ResourceOwner) throws {
        guard try Bool.fetchOne(db, sql: "SELECT 1 FROM \(owner.type) WHERE id = ?", arguments: [owner.id]) == true else {
            throw CommandError.notFound(owner.id)
        }
    }

    static func sameSource(_ row: Row, _ source: ValueSource) -> Bool {
        row["origin"] as String == source.origin.rawValue && row["selected_by"] as String == source.selectedBy
            && row["provider"] as String == source.provider && row["provider_item_id"] as String? == source.providerItemID
            && row["source_url"] as String? == source.sourceURL && row["confidence"] as Double? == source.confidence
            && row["match_kind"] as String? == source.matchKind
    }

    /// Returns whether the link changed.
    private func putResourceLink(_ db: Database, _ owner: ResourceOwner, role: String, hash: String?, format: String?,
                                 source: ValueSource, keepEmbedded: Bool, now: Int64) throws -> Bool {
        let current = try Row.fetchOne(db, sql: "SELECT * FROM resource_link WHERE owner_type = ? AND owner_id = ? AND role = ?",
                                       arguments: [owner.type, owner.id, role])
        if let current, !source.userSelected, (current["selected_by"] as String) == "user" { return false }
        let oldHash: String? = current?["resource_hash"]
        if hash == nil, !source.userSelected {
            guard current != nil else { return false }
            try db.execute(sql: "DELETE FROM resource_link WHERE owner_type = ? AND owner_id = ? AND role = ?", arguments: [owner.type, owner.id, role])
            if let oldHash { try Self.releaseResource(db, oldHash, now: now) }
            return true
        }
        if let current, oldHash == hash, current["format"] as String? == format, Self.sameSource(current, source) { return false }
        if keepEmbedded, let current, (current["origin"] as String) == "embedded", let oldHash, oldHash != hash, source.origin != .embedded {
            let previous = try String.fetchOne(db, sql: """
                SELECT resource_hash FROM resource_link WHERE owner_type = ? AND owner_id = ? AND role = 'artwork.embedded'
                """, arguments: [owner.type, owner.id])
            try db.execute(sql: """
                INSERT OR REPLACE INTO resource_link (owner_type, owner_id, role, resource_hash, format, \(ValueSource.columns))
                SELECT owner_type, owner_id, 'artwork.embedded', resource_hash, format, \(ValueSource.columns)
                FROM resource_link WHERE owner_type = ? AND owner_id = ? AND role = ?
                """, arguments: [owner.type, owner.id, role])
            if let previous, previous != oldHash { try Self.releaseResource(db, previous, now: now) }
        }
        try db.execute(sql: """
            INSERT OR REPLACE INTO resource_link (owner_type, owner_id, role, resource_hash, format, \(ValueSource.columns))
            VALUES (?, ?, ?, ?, ?, \(ValueSource.placeholders))
            """, arguments: StatementArguments([owner.type, owner.id, role, hash, format] + source.arguments))
        if let hash { try Self.cancelCandidate(db, hash) }
        if let oldHash, oldHash != hash { try Self.releaseResource(db, oldHash, now: now) }
        return true
    }

    /// A resource no link uses any more: files wait for GC, inline lyrics go now.
    static func releaseResource(_ db: Database, _ hash: String, now: Int64) throws {
        guard let storage = try String.fetchOne(db, sql: "SELECT storage FROM resource WHERE hash = ?", arguments: [hash]) else { return }
        if storage == "file" {
            try releaseIfUnreferenced(db, area: .artwork, hash: hash, now: now)
        } else {
            try db.execute(sql: "DELETE FROM resource WHERE hash = ? AND NOT EXISTS (SELECT 1 FROM resource_link WHERE resource_hash = ?)",
                           arguments: [hash, hash])
        }
    }

    /// v1 stamps an artist or album entry's `updatedAt` when its artwork
    /// changes (the "recently updated" sort); motion artwork does not count.
    private static func entryArtworkChanged(_ db: Database, _ owner: ResourceOwner, context: CommandContext) throws {
        switch owner {
        case .album(let id):
            try db.execute(sql: "UPDATE album SET updated_at = ?, updated_seq = ? WHERE id = ?", arguments: [context.now, context.seq, id])
        case .artist(let id):
            try db.execute(sql: "UPDATE artist SET updated_at = ?, updated_seq = ? WHERE id = ?", arguments: [context.now, context.seq, id])
        case .track, .playlist:
            break
        }
    }

    /// Flags and batch entries after an owner's links changed.
    func ownerChanged(_ db: Database, _ owner: ResourceOwner, context: inout CommandContext) throws {
        context.batch.resources.insert(owner.id)
        switch owner {
        case .track(let id):
            try Self.syncResourceFlags(db, trackID: id)
            try db.execute(sql: "UPDATE track SET updated_seq = ? WHERE id = ?", arguments: [context.seq, id])
            context.trackUpdated(id, [.display])
        case .album(let id):
            try db.execute(sql: "UPDATE album SET updated_seq = ? WHERE id = ?", arguments: [context.seq, id])
            context.batch.albums.insert(id)
        case .artist(let id):
            try db.execute(sql: "UPDATE artist SET updated_seq = ? WHERE id = ?", arguments: [context.seq, id])
            context.batch.artists.insert(id)
        case .playlist(let id):
            try db.execute(sql: """
                UPDATE playlist SET artwork_mode = CASE
                  WHEN EXISTS (SELECT 1 FROM resource_link WHERE owner_type = 'playlist' AND owner_id = ?1 AND role = 'playlist.custom' AND resource_hash IS NOT NULL) THEN 'custom'
                  WHEN EXISTS (SELECT 1 FROM resource_link WHERE owner_type = 'playlist' AND owner_id = ?1 AND role = 'playlist.generated' AND resource_hash IS NOT NULL) THEN 'generated'
                  ELSE 'none' END,
                  updated_seq = ?2,
                  -- A cover made here is no change of the user's.
                  updated_at = CASE WHEN artwork_mode = 'custom'
                    OR EXISTS (SELECT 1 FROM resource_link WHERE owner_type = 'playlist' AND owner_id = ?1 AND role = 'playlist.custom' AND resource_hash IS NOT NULL)
                    THEN ?3 ELSE updated_at END
                WHERE id = ?1
                """, arguments: [id, context.seq, context.now])
            context.batch.playlists.insert(id)
        }
    }

    /// `has_artwork` / `has_lyrics` / `has_motion` from the track's own
    /// links (`nil`: every track). Album motion shows through in rows.
    static func syncResourceFlags(_ db: Database, trackID: String?) throws {
        try db.execute(sql: """
            UPDATE track SET
              has_artwork = EXISTS (SELECT 1 FROM resource_link WHERE owner_type = 'track' AND owner_id = track.id AND role = 'artwork' AND resource_hash IS NOT NULL),
              has_lyrics = EXISTS (SELECT 1 FROM resource_link WHERE owner_type = 'track' AND owner_id = track.id AND role LIKE 'lyrics.%' AND resource_hash IS NOT NULL),
              has_motion = EXISTS (SELECT 1 FROM motion_link WHERE owner_type = 'track' AND owner_id = track.id AND motion_hash IS NOT NULL)
            """ + (trackID == nil ? "" : " WHERE id = ?"), arguments: trackID.map { [$0] } ?? [])
    }

    // MARK: Reads (short transactions)

    public func resourceLinks(_ owner: ResourceOwner) throws -> [ResourceLink] {
        try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM resource_link WHERE owner_type = ? AND owner_id = ? ORDER BY role", arguments: [owner.type, owner.id])
                .map { ResourceLink(role: $0["role"], hash: $0["resource_hash"], format: $0["format"], provenance: RecordedSource(row: $0)) }
        }
    }

    public func motionLinks(_ owner: ResourceOwner) throws -> [MotionLink] {
        try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM motion_link WHERE owner_type = ? AND owner_id = ? ORDER BY variant", arguments: [owner.type, owner.id])
                .map { MotionLink(variant: $0["variant"], hash: $0["motion_hash"], loopStartMs: $0["loop_start_ms"],
                                  loopDurationMs: $0["loop_duration_ms"], provenance: RecordedSource(row: $0)) }
        }
    }

    /// The track's lyrics texts, TTML first (v1 preference), then LRC, then text.
    public func lyrics(_ trackID: String) throws -> [Lyrics] {
        try pool.read { db in try Self.lyrics(db, trackID: trackID) }
    }

    static func lyrics(_ db: Database, trackID: String) throws -> [Lyrics] {
        try Row.fetchAll(db, sql: """
            SELECT rl.*, rd.data FROM resource_link rl JOIN resource_data rd ON rd.hash = rl.resource_hash
            WHERE rl.owner_type = 'track' AND rl.owner_id = ? AND rl.role LIKE 'lyrics.%'
            """, arguments: [trackID]).compactMap { row -> Lyrics? in
            guard let format = LyricsFormat(rawValue: String((row["role"] as String).dropFirst("lyrics.".count))) else { return nil }
            return Lyrics(format: format, text: String(decoding: row["data"] as Data, as: UTF8.self), provenance: RecordedSource(row: row))
        }
        .sorted { LyricsFormat.allCases.firstIndex(of: $0.format)! < LyricsFormat.allCases.firstIndex(of: $1.format)! }
    }

    /// The original image file, for ImageIO decoding at the target size (§6.2).
    public func artworkFileURL(hash: String) throws -> URL? {
        try pool.read { db in try String.fetchOne(db, sql: "SELECT ext FROM resource WHERE hash = ? AND storage = 'file'", arguments: [hash]) }
            .map { artwork.url(hash: hash, ext: $0) }
    }

    public func motionFileURL(hash: String) throws -> URL? {
        try pool.read { db in try String.fetchOne(db, sql: "SELECT ext FROM motion_artwork WHERE hash = ?", arguments: [hash]) }
            .map { motion.url(hash: hash, ext: $0) }
    }

    // MARK: Provenance check (§5.5)

    /// Rows whose source columns break the §5.5 table. Keys name the rule.
    package static func provenanceProblems(_ db: Database) throws -> [String: Int] {
        var problems: [String: Int] = [:]
        let rules: [(String, String)] = [
            ("legacyOnLink", "SELECT count(*) FROM resource_link WHERE origin = 'legacy'"),
            ("legacyOnMotion", "SELECT count(*) FROM motion_link WHERE origin = 'legacy'"),
            ("unknownOnValue", "SELECT count(*) FROM metadata_value WHERE origin = 'unknown'"),
            ("userOriginAuto", """
                SELECT (SELECT count(*) FROM metadata_value WHERE origin IN ('user','user_file') AND selected_by = 'auto')
                     + (SELECT count(*) FROM resource_link WHERE origin IN ('user','user_file') AND selected_by = 'auto')
                     + (SELECT count(*) FROM motion_link WHERE origin IN ('user','user_file') AND selected_by = 'auto')
                """),
            ("autoOriginUser", """
                SELECT (SELECT count(*) FROM metadata_value WHERE origin IN ('local_file','inferred','generated','legacy') AND selected_by = 'user')
                     + (SELECT count(*) FROM resource_link WHERE origin IN ('local_file','inferred','generated') AND selected_by = 'user')
                     + (SELECT count(*) FROM motion_link WHERE origin IN ('local_file','inferred','generated') AND selected_by = 'user')
                """),
        ]
        for (name, sql) in rules {
            let count = try Int.fetchOne(db, sql: sql) ?? 0
            if count > 0 { problems[name] = count }
        }
        return problems
    }
}
