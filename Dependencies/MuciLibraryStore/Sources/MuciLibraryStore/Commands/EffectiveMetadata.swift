import Foundation
import GRDB

/// design §5.1–§5.3: effective values from the source rows, written back to
/// the entity columns in the same transaction as the change.
enum EffectiveMetadata {
    struct Candidate {
        var value: DatabaseValue
        var origin: String
        var selectedBy: String
        var confidence: Double?
        var recordedAt: Int64?
    }

    /// The effective value: a user row wins even when empty (the user
    /// cleared the field); then legacy (D7), embedded, network by confidence
    /// then time, inferred by confidence. Automatic rows with no text do not
    /// count. `nil`: no source has a value.
    static func choose(_ rows: [Candidate]) -> DatabaseValue? {
        chooseIndex(rows).map { rows[$0].value }
    }

    /// Which candidate `choose` takes.
    static func chooseIndex(_ rows: [Candidate]) -> Int? {
        if let user = rows.firstIndex(where: { $0.selectedBy == "user" }) { return user }
        let usable = rows.indices.filter { index in
            let row = rows[index]
            if row.value.isNull { return false }
            if let text = String.fromDatabaseValue(row.value) { return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            return true
        }
        for origin in ["legacy", "embedded"] {
            if let index = usable.first(where: { rows[$0].origin == origin }) { return index }
        }
        for origin in ["network", "inferred"] {
            let best = usable.filter { rows[$0].origin == origin }.max {
                (rows[$0].confidence ?? 0, rows[$0].recordedAt ?? 0) < (rows[$1].confidence ?? 0, rows[$1].recordedAt ?? 0)
            }
            if let best { return best }
        }
        return nil
    }

    /// Source rows of `fields` for these entities, by entity then field.
    static func candidates(_ db: Database, type: String, ids: [String], fields: Set<String>) throws -> [String: [String: [Candidate]]] {
        var result: [String: [String: [Candidate]]] = [:]
        let rows = try Row.fetchCursor(db, sql: """
            SELECT entity_id, field, value, origin, selected_by, confidence, recorded_at FROM metadata_value
            WHERE entity_type = ? AND entity_id IN (SELECT value FROM json_each(?)) AND field IN (SELECT value FROM json_each(?))
            """, arguments: [type, jsonArray(ids), jsonArray(fields.sorted())])
        while let row = try rows.next() {
            let candidate = Candidate(value: row["value"], origin: row["origin"], selectedBy: row["selected_by"],
                                      confidence: row["confidence"], recordedAt: row["recorded_at"])
            result[row["entity_id"], default: [:]][row["field"], default: []].append(candidate)
        }
        return result
    }

    static func jsonArray(_ values: [String]) -> String {
        String(decoding: (try? JSONEncoder().encode(values)) ?? Data("[]".utf8), as: UTF8.self)
    }

    static func text(_ value: DatabaseValue?) -> String? {
        guard let value, !value.isNull else { return nil }
        if let text = String.fromDatabaseValue(value) { return text }
        if let number = Int64.fromDatabaseValue(value) { return String(number) }
        return nil
    }

    static func integer(_ value: DatabaseValue?) -> Int64? {
        guard let value, !value.isNull else { return nil }
        if let number = Int64.fromDatabaseValue(value) { return number }
        if let text = String.fromDatabaseValue(value) { return Int64(text.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    static func flag(_ value: DatabaseValue?) -> Bool? {
        guard let value, !value.isNull else { return nil }
        if let flag = Bool.fromDatabaseValue(value) { return flag }
        return nil
    }

    /// First genre of a `genreTags` value (a JSON list, or plain text).
    static func firstGenre(_ value: DatabaseValue?) -> String? {
        guard let text = text(value) else { return nil }
        if text.hasPrefix("["), let list = try? JSONDecoder().decode([String].self, from: Data(text.utf8)) {
            return list.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        }
        return text.isEmpty ? nil : text
    }
}

// MARK: - Tracks

/// The effective column values of one track (the `track` row's metadata part).
struct TrackColumns: Equatable {
    var title: String
    var artist: String
    var album: String
    var albumArtist: String?
    var year: Int64?
    var genre: String?
    var releaseDate: String?
    var trackNumber: Int64?
    var discNumber: Int64?
    var lyricsOffsetMs: Int64

    /// Fields whose rows decide these columns.
    static let fields: Set<String> = ["title", "artist", "album", "albumArtist", "releaseDate", "releaseYear", "genreTags",
                                      "trackNumber", "discNumber", "lyricsTimeOffsetMs"]
    /// Fields that move a track to another album when they change (§5.3).
    static let placementFields: Set<String> = ["album", "albumArtist", "albumGroupKey", "compilation", "musicBrainzReleaseID"]

    init(row: Row) {
        title = row["title"]
        artist = row["artist_display"]
        album = row["album_title"]
        albumArtist = row["album_artist_display"]
        year = row["year"]
        genre = row["genre"]
        releaseDate = row["release_date"]
        trackNumber = row["track_number"]
        discNumber = row["disc_number"]
        lyricsOffsetMs = row["lyrics_offset_ms"]
    }

    /// `fileName`: the title when no source has one (v1's file name fallback).
    init(candidates: [String: [EffectiveMetadata.Candidate]], fileName: String) {
        func pick(_ field: String) -> DatabaseValue? { EffectiveMetadata.choose(candidates[field] ?? []) }
        let typedTitle = EffectiveMetadata.text(pick("title"))?.trimmingCharacters(in: .whitespacesAndNewlines)
        title = typedTitle.flatMap { $0.isEmpty ? nil : $0 } ?? (fileName as NSString).deletingPathExtension
        artist = EffectiveMetadata.text(pick("artist")) ?? ""
        album = EffectiveMetadata.text(pick("album")) ?? ""
        albumArtist = EffectiveMetadata.text(pick("albumArtist"))
        // A user value of "" is the user clearing the date.
        releaseDate = EffectiveMetadata.text(pick("releaseDate")).flatMap { $0.isEmpty ? nil : $0 }
        // As the migration fills `year`: from the release date, else the release year.
        year = releaseDate.flatMap { Int64($0.prefix(4)) } ?? EffectiveMetadata.integer(pick("releaseYear"))
        genre = EffectiveMetadata.firstGenre(pick("genreTags"))
        trackNumber = EffectiveMetadata.integer(pick("trackNumber"))
        discNumber = EffectiveMetadata.integer(pick("discNumber"))
        lyricsOffsetMs = EffectiveMetadata.integer(pick("lyricsTimeOffsetMs")) ?? 0
    }

    /// Only the columns whose fields were touched move to `new`; the rest
    /// keep their stored value (design §5.2: affected fields only).
    func merging(_ new: TrackColumns, fields touched: Set<String>) -> TrackColumns {
        var result = self
        if touched.contains("title") { result.title = new.title }
        if touched.contains("artist") { result.artist = new.artist }
        if touched.contains("album") { result.album = new.album }
        if touched.contains("albumArtist") { result.albumArtist = new.albumArtist }
        if !touched.isDisjoint(with: ["releaseDate", "releaseYear"]) {
            result.releaseDate = new.releaseDate
            result.year = new.year
        }
        if touched.contains("genreTags") { result.genre = new.genre }
        if touched.contains("trackNumber") { result.trackNumber = new.trackNumber }
        if touched.contains("discNumber") { result.discNumber = new.discNumber }
        if touched.contains("lyricsTimeOffsetMs") { result.lyricsOffsetMs = new.lyricsOffsetMs }
        return result
    }
}

extension LibraryStore {
    /// Recomputes the touched fields of these tracks and writes back what
    /// changed: columns, sort keys, `updated_seq`, `search_seq`, artist
    /// credits (§5.3) and album membership (D9: only this track).
    func applyTrackFields(_ db: Database, ids: [String], touched: Set<String>, context: inout CommandContext) throws {
        let columnFields = touched.intersection(TrackColumns.fields)
        let placement = !touched.isDisjoint(with: TrackColumns.placementFields)
        guard !columnFields.isEmpty || placement else { return }
        let candidates = try EffectiveMetadata.candidates(db, type: "track", ids: ids,
                                                          fields: columnFields.union(placement ? TrackColumns.placementFields : []))
        for id in ids {
            guard let row = try Row.fetchOne(db, sql: """
                SELECT t.*, m.original_file_name FROM track t JOIN media_asset m ON m.id = t.media_asset_id WHERE t.id = ?
                """, arguments: [id]) else { continue }
            let old = TrackColumns(row: row)
            let fresh = TrackColumns(candidates: candidates[id] ?? [:], fileName: row["original_file_name"])
            let new = old.merging(fresh, fields: columnFields)
            var groups: Set<LibraryChangeBatch.FieldGroup> = []
            if new != old {
                groups.insert(.display)
                let textChanged = new.title != old.title || new.artist != old.artist || new.album != old.album
                    || new.albumArtist != old.albumArtist || new.genre != old.genre
                if new.title != old.title || new.artist != old.artist || new.album != old.album { groups.insert(.order) }
                try db.execute(sql: """
                    UPDATE track SET title = ?, artist_display = ?, album_title = ?, album_artist_display = ?, year = ?, genre = ?,
                      release_date = ?, track_number = ?, disc_number = ?, lyrics_offset_ms = ?,
                      title_sort = ?, artist_sort = ?, album_sort = ?, updated_seq = ?, search_seq = CASE WHEN ? THEN ? ELSE search_seq END
                    WHERE id = ?
                    """, arguments: [new.title, new.artist, new.album, new.albumArtist, new.year, new.genre, new.releaseDate,
                                     new.trackNumber, new.discNumber, new.lyricsOffsetMs,
                                     collation.key(new.title), collation.key(new.artist), collation.key(new.album),
                                     context.seq, textChanged, context.seq, id])
            }
            if new.artist != old.artist, try rebuildTrackArtists(db, trackID: id, artist: new.artist, context: &context) {
                groups.insert(.membership)
            }
            let placementChanged = placement && (new.album != old.album || new.albumArtist != old.albumArtist
                || !touched.isDisjoint(with: ["albumGroupKey", "compilation", "musicBrainzReleaseID"]))
            if placementChanged {
                let values = candidates[id] ?? [:]
                let current: String? = row["album_id"]
                let target = try placeInAlbum(db, trackID: id, columns: new, values: values, current: current, context: &context)
                if target != current {
                    try db.execute(sql: "UPDATE track SET album_id = ?, updated_seq = ? WHERE id = ?", arguments: [target, context.seq, id])
                    if let current {
                        try db.execute(sql: "DELETE FROM album_track_number WHERE album_id = ? AND track_id = ?", arguments: [current, id])
                        try db.execute(sql: "DELETE FROM collection_custom_position WHERE scope_type = 'album' AND scope_id = ? AND item_id = ?",
                                       arguments: [current, id])
                        context.batch.albums.insert(current)
                    }
                    if let target { context.batch.albums.insert(target) }
                    groups.insert(.membership)
                }
            }
            if !groups.isEmpty { context.trackUpdated(id, groups) }
        }
    }

    /// Rebuilds `track_artist` from the effective artist string with the
    /// kept splitting rules (§5.3); artists are reused by canonical name.
    /// Composers, producers and conductors stay, as they are not part of it.
    /// Returns whether the credits changed.
    func rebuildTrackArtists(_ db: Database, trackID: String, artist: String, context: inout CommandContext) throws -> Bool {
        let components = LibraryText.artistComponents(artist)
        let old = try Row.fetchAll(db, sql: "SELECT artist_id, credited_name FROM track_artist WHERE track_id = ? AND \(Self.isPerformer) ORDER BY role, position",
                                   arguments: [trackID]).map { ($0["artist_id"] as String, $0["credited_name"] as String) }
        var new: [(String, String)] = []
        for component in components {
            let id = try artistID(db, canonicalName: component.canonicalName, displayName: component.displayName, context: &context)
            new.append((id, component.displayName))
        }
        guard old.map(\.0) != new.map(\.0) || old.map(\.1) != new.map(\.1) else { return false }
        try db.execute(sql: "DELETE FROM track_artist WHERE track_id = ? AND \(Self.isPerformer)", arguments: [trackID])
        for (position, credit) in new.enumerated() {
            try db.execute(sql: "INSERT INTO track_artist (track_id, role, position, artist_id, credited_name) VALUES (?, 'primary', ?, ?, ?)",
                           arguments: [trackID, position, credit.0, credit.1])
        }
        let remaining = Set(try String.fetchAll(db, sql: "SELECT artist_id FROM track_artist WHERE track_id = ?", arguments: [trackID]))
        let removed = Set(old.map(\.0)).subtracting(remaining)
        if !removed.isEmpty {
            try db.execute(sql: """
                DELETE FROM collection_custom_position
                WHERE scope_type = 'artist' AND item_id = ? AND scope_id IN (SELECT value FROM json_each(?))
                """, arguments: [trackID, EffectiveMetadata.jsonArray(Array(removed))])
        }
        context.batch.artists.formUnion(old.map(\.0) + new.map(\.0))
        return true
    }

    static let isPerformer = "role NOT IN ('composer', 'producer', 'conductor')"

    /// The user's own list of who made the song; `nil` goes back to the
    /// artist string.
    func putCredits(_ db: Database, trackID: String, credits: [CreditInput]?, context: inout CommandContext) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let text = try credits.map { String(decoding: try encoder.encode($0), as: UTF8.self) }
        let field = "artistCredits"
        let old = try String.fetchOne(db, sql: """
            SELECT value FROM metadata_value WHERE entity_type = 'track' AND entity_id = ? AND field = ? AND selected_by = 'user'
            """, arguments: [trackID, field])
        guard text != old else { return }
        let oldArtists = Set(try String.fetchAll(db, sql: "SELECT artist_id FROM track_artist WHERE track_id = ?", arguments: [trackID]))
        context.batch.artists.formUnion(oldArtists)
        try db.execute(sql: "DELETE FROM track_artist WHERE track_id = ?", arguments: [trackID])
        if let credits {
            _ = try putMetadata(db, type: "track", id: trackID, field: field, value: text.map { .text($0) }, source: .user(at: context.now))
            var positions: [String: Int] = [:]
            for credit in credits {
                let name = LibraryText.collapsedWhitespace(credit.name)
                guard !name.isEmpty else { continue }
                let canonical = credit.canonicalName.flatMap { $0.isEmpty ? nil : $0 } ?? LibraryText.normalizeArtist(name)
                let artist = try artistID(db, canonicalName: canonical, displayName: name, context: &context)
                let position = positions[credit.role, default: 0]
                try db.execute(sql: "INSERT INTO track_artist (track_id, role, position, artist_id, credited_name) VALUES (?, ?, ?, ?, ?)",
                               arguments: [trackID, credit.role, position, artist, name])
                positions[credit.role] = position + 1
                context.batch.artists.insert(artist)
            }
        } else {
            try db.execute(sql: "DELETE FROM metadata_value WHERE entity_type = 'track' AND entity_id = ? AND field = ? AND selected_by = 'user'",
                           arguments: [trackID, field])
            let artist = try String.fetchOne(db, sql: "SELECT artist_display FROM track WHERE id = ?", arguments: [trackID]) ?? ""
            _ = try rebuildTrackArtists(db, trackID: trackID, artist: artist, context: &context)
        }
        let newArtists = Set(try String.fetchAll(db, sql: "SELECT artist_id FROM track_artist WHERE track_id = ?", arguments: [trackID]))
        let removedArtists = oldArtists.subtracting(newArtists)
        if !removedArtists.isEmpty {
            try db.execute(sql: """
                DELETE FROM collection_custom_position
                WHERE scope_type = 'artist' AND item_id = ? AND scope_id IN (SELECT value FROM json_each(?))
                """, arguments: [trackID, EffectiveMetadata.jsonArray(Array(removedArtists))])
        }
        try context.searchTextChanged(db, tracks: [trackID])
        context.trackUpdated(trackID, [.sources, .membership])
    }

    /// The artist with this canonical name (the undisambiguated one first),
    /// created when there is none.
    func artistID(_ db: Database, canonicalName: String, displayName: String, context: inout CommandContext) throws -> String {
        if let id = try String.fetchOne(db, sql: """
            SELECT id FROM artist WHERE canonical_name = ? ORDER BY disambiguation != '', created_at LIMIT 1
            """, arguments: [canonicalName]) { return id }
        let id = UUID().uuidString
        try db.execute(sql: """
            INSERT INTO artist (id, canonical_name, disambiguation, display_name, sort_name, updated_seq, created_at, updated_at)
            VALUES (?, ?, '', ?, ?, ?, ?, ?)
            """, arguments: [id, canonicalName, displayName, collation.key(displayName), context.seq, context.now, context.now])
        context.batch.artists.insert(id)
        return id
    }
}
