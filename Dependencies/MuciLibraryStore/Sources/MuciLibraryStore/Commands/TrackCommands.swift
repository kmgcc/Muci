import Foundation
import GRDB

/// Which migration-kept values (D7) to release.
public enum LegacyScope: Sendable, Hashable {
    case tracks([String])
    case albums([String])
    case artists([String])
    case library
}

extension LibraryStore {
    // MARK: Metadata (design §5)

    /// Writes metadata values of one source to these tracks and recomputes
    /// what they show. With a user source a `nil` value records that the
    /// user cleared the field; with an automatic source it removes that
    /// source's row. Rows equal to what is stored are not rewritten.
    @discardableResult
    public func setTrackMetadata(_ ids: [String], _ values: [MetadataField: FieldValue?], source: ValueSource) async throws -> LibraryChangeBatch? {
        guard !ids.isEmpty, !values.isEmpty else { return nil }
        return try await perform(now: source.recordedAt) { db, context in
            let known = try self.existingTracks(db, ids)
            var touched: Set<String> = []
            for id in ids where known.contains(id) {
                for (field, value) in values {
                    if try self.putMetadata(db, type: "track", id: id, field: field.rawValue, value: value, source: source) {
                        touched.insert(field.rawValue)
                        context.trackUpdated(id, [.sources])
                    }
                    // Editing the artist string drops structured credits (fallback credit).
                    if field == .artist, source.userSelected {
                        try db.execute(sql: "DELETE FROM metadata_value WHERE entity_type = 'track' AND entity_id = ? AND field = 'artistCredits' AND selected_by = 'user'",
                                       arguments: [id])
                    }
                }
            }
            try self.applyTrackFields(db, ids: ids.filter { known.contains($0) }, touched: touched, context: &context)
        }
    }

    /// Undoes user corrections: the fields fall back to the next source.
    @discardableResult
    public func clearUserMetadata(_ ids: [String], fields: [MetadataField]) async throws -> LibraryChangeBatch? {
        try await deleteRows(type: "track", ids: ids, fields: fields.map(\.rawValue), condition: "selected_by = 'user'")
    }

    /// D7: removes the values kept from v1 so each field falls back to its
    /// recorded sources. `fields` nil releases every field.
    @discardableResult
    public func releaseLegacyValues(_ scope: LegacyScope, fields: [MetadataField]? = nil) async throws -> LibraryChangeBatch? {
        let names = fields?.map(\.rawValue)
        switch scope {
        case .tracks(let ids): return try await deleteRows(type: "track", ids: ids, fields: names, condition: "origin = 'legacy'")
        case .albums(let ids): return try await deleteRows(type: "album", ids: ids, fields: names, condition: "origin = 'legacy'")
        case .artists(let ids): return try await deleteRows(type: "artist", ids: ids, fields: names, condition: "origin = 'legacy'")
        case .library:
            return try await perform { db, context in
                for type in ["track", "album", "artist"] {
                    let ids = try String.fetchAll(db, sql: """
                        SELECT DISTINCT entity_id FROM metadata_value WHERE entity_type = ? AND origin = 'legacy'
                        """ + (names == nil ? "" : " AND field IN (SELECT value FROM json_each(?))"),
                        arguments: names == nil ? [type] : [type, EffectiveMetadata.jsonArray(names!)])
                    try self.deleteRows(db, type: type, ids: ids, fields: names, condition: "origin = 'legacy'", context: &context)
                }
            }
        }
    }

    /// How many fields still show a value kept from v1 (D7).
    public func legacyValueCount(_ scope: LegacyScope = .library) throws -> Int {
        let target: (type: String, ids: [String])? = switch scope {
        case .tracks(let ids): ("track", ids)
        case .albums(let ids): ("album", ids)
        case .artists(let ids): ("artist", ids)
        case .library: nil
        }
        return try pool.read { db in
            try Int.fetchOne(db, sql: """
                SELECT count(*) FROM metadata_value m WHERE origin = 'legacy'
                  \(target == nil ? "" : "AND entity_type = ? AND entity_id IN (SELECT value FROM json_each(?))")
                  AND NOT EXISTS (SELECT 1 FROM metadata_value u WHERE u.entity_type = m.entity_type AND u.entity_id = m.entity_id
                                  AND u.field = m.field AND u.selected_by = 'user')
                """, arguments: target.map { [$0.type, EffectiveMetadata.jsonArray($0.ids)] } ?? []) ?? 0
        }
    }

    private func deleteRows(type: String, ids: [String], fields: [String]?, condition: String) async throws -> LibraryChangeBatch? {
        guard !ids.isEmpty else { return nil }
        return try await perform { db, context in
            try self.deleteRows(db, type: type, ids: ids, fields: fields, condition: condition, context: &context)
        }
    }

    private func deleteRows(_ db: Database, type: String, ids: [String], fields: [String]?, condition: String,
                            context: inout CommandContext) throws {
        let rows = try Row.fetchAll(db, sql: """
            DELETE FROM metadata_value WHERE entity_type = ? AND entity_id IN (SELECT value FROM json_each(?)) AND \(condition)
            """ + (fields == nil ? "" : " AND field IN (SELECT value FROM json_each(?))") + " RETURNING entity_id, field",
            arguments: fields == nil ? [type, EffectiveMetadata.jsonArray(ids)] : [type, EffectiveMetadata.jsonArray(ids), EffectiveMetadata.jsonArray(fields!)])
        var touched: [String: Set<String>] = [:]
        for row in rows { touched[row["entity_id"], default: []].insert(row["field"]) }
        guard !touched.isEmpty else { return }
        switch type {
        case "track":
            // Group tracks by the fields they lost so each recompute is narrow.
            var byFields: [Set<String>: [String]] = [:]
            for (id, fields) in touched { byFields[fields, default: []].append(id) }
            for (fields, ids) in byFields {
                for id in ids { context.trackUpdated(id, [.sources]) }
                try applyTrackFields(db, ids: ids, touched: fields, context: &context)
            }
        case "album":
            try applyAlbumFields(db, ids: Array(touched.keys), context: &context)
        default:
            for id in touched.keys {
                try db.execute(sql: "UPDATE artist SET updated_seq = ? WHERE id = ?", arguments: [context.seq, id])
                context.batch.artists.insert(id)
            }
        }
    }

    /// Writes or removes one source row. Returns whether anything changed.
    func putMetadata(_ db: Database, type: String, id: String, field: String, value: FieldValue?, source: ValueSource) throws -> Bool {
        try source.validate()
        let stored = value?.databaseValue ?? .null
        if source.userSelected {
            let existing = try Row.fetchOne(db, sql: """
                SELECT value, origin, provider FROM metadata_value WHERE entity_type = ? AND entity_id = ? AND field = ? AND selected_by = 'user'
                """, arguments: [type, id, field])
            if let existing, existing["value"] as DatabaseValue == stored, existing["origin"] as String == source.origin.rawValue,
               existing["provider"] as String == source.provider { return false }
            try db.execute(sql: "DELETE FROM metadata_value WHERE entity_type = ? AND entity_id = ? AND field = ? AND selected_by = 'user'",
                           arguments: [type, id, field])
        } else {
            let row = try Row.fetchOne(db, sql: """
                SELECT value, provider_item_id, source_url, confidence, match_kind FROM metadata_value
                WHERE entity_type = ? AND entity_id = ? AND field = ? AND selected_by = 'auto' AND origin = ? AND provider = ?
                """, arguments: [type, id, field, source.origin.rawValue, source.provider])
            let existing: DatabaseValue? = row?["value"]
            guard value != nil else {
                guard existing != nil else { return false }
                try db.execute(sql: """
                    DELETE FROM metadata_value WHERE entity_type = ? AND entity_id = ? AND field = ? AND selected_by = 'auto' AND origin = ? AND provider = ?
                    """, arguments: [type, id, field, source.origin.rawValue, source.provider])
                return true
            }
            if let row, existing == stored, row["provider_item_id"] as String? == source.providerItemID,
               row["source_url"] as String? == source.sourceURL, row["confidence"] as Double? == source.confidence,
               row["match_kind"] as String? == source.matchKind { return false }
        }
        try db.execute(sql: """
            INSERT OR REPLACE INTO metadata_value (entity_type, entity_id, field, value, \(ValueSource.columns))
            VALUES (?, ?, ?, ?, \(ValueSource.placeholders))
            """, arguments: StatementArguments([type, id, field, stored] + source.arguments))
        return true
    }

    func existingTracks(_ db: Database, _ ids: [String]) throws -> Set<String> {
        Set(try String.fetchAll(db, sql: "SELECT id FROM track WHERE id IN (SELECT value FROM json_each(?))", arguments: [EffectiveMetadata.jsonArray(ids)]))
    }

    // MARK: Album and artist metadata

    /// Writes album metadata (description, release date, …) and recomputes
    /// the album's year.
    @discardableResult
    public func setAlbumMetadata(_ ids: [String], _ values: [MetadataField: FieldValue?], source: ValueSource) async throws -> LibraryChangeBatch? {
        try await setEntityMetadata(type: "album", ids: ids, values: values, source: source)
    }

    @discardableResult
    public func setArtistMetadata(_ ids: [String], _ values: [MetadataField: FieldValue?], source: ValueSource) async throws -> LibraryChangeBatch? {
        try await setEntityMetadata(type: "artist", ids: ids, values: values, source: source)
    }

    private func setEntityMetadata(type: String, ids: [String], values: [MetadataField: FieldValue?], source: ValueSource) async throws -> LibraryChangeBatch? {
        guard !ids.isEmpty, !values.isEmpty else { return nil }
        return try await perform(now: source.recordedAt) { db, context in
            let known = Set(try String.fetchAll(db, sql: "SELECT id FROM \(type) WHERE id IN (SELECT value FROM json_each(?))",
                                                arguments: [EffectiveMetadata.jsonArray(ids)]))
            var changed: [String] = []
            for id in ids where known.contains(id) {
                var any = false
                for (field, value) in values {
                    any = try self.putMetadata(db, type: type, id: id, field: field.rawValue, value: value, source: source) || any
                }
                if any { changed.append(id) }
            }
            guard !changed.isEmpty else { return }
            if type == "album" {
                try self.applyAlbumFields(db, ids: changed, context: &context)
            } else {
                for id in changed {
                    try db.execute(sql: "UPDATE artist SET updated_seq = ? WHERE id = ?", arguments: [context.seq, id])
                    context.batch.artists.insert(id)
                }
            }
        }
    }

    /// Album columns that come from metadata: the year (release year, else
    /// the release date's year).
    func applyAlbumFields(_ db: Database, ids: [String], context: inout CommandContext) throws {
        let candidates = try EffectiveMetadata.candidates(db, type: "album", ids: ids, fields: ["releaseYear", "releaseDate"])
        for id in ids {
            let values = candidates[id] ?? [:]
            let year = EffectiveMetadata.integer(EffectiveMetadata.choose(values["releaseYear"] ?? []))
                ?? EffectiveMetadata.text(EffectiveMetadata.choose(values["releaseDate"] ?? [])).flatMap { Int64($0.prefix(4)) }
            try db.execute(sql: "UPDATE album SET year = ?, updated_seq = ? WHERE id = ?", arguments: [year, context.seq, id])
            context.batch.albums.insert(id)
        }
    }
}
