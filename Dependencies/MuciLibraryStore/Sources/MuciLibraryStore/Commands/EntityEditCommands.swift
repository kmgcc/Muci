import Foundation
import GRDB
import Synchronization

/// One save of the artist or album editor (v1 `saveArtistEdits`,
/// `saveAlbumEdits`): the user's values, artwork and lookup IDs.
public struct EntityEdit: Sendable {
    /// `nil` clears a field.
    public var values: [MetadataField: FieldValue?] = [:]
    /// `.some(nil)`: the user removed the artwork.
    public var artwork: String??
    /// Per provider ("qqmusic"): the matched ID, or `nil` to forget it.
    public var externalIDs: [String: String?] = [:]
    /// Albums only. `.some(nil)` follows the automatic judgement again.
    public var loudnessUnified: Bool??

    public init(values: [MetadataField: FieldValue?] = [:], artwork: String?? = nil,
                externalIDs: [String: String?] = [:], loudnessUnified: Bool?? = nil) {
        self.values = values
        self.artwork = artwork
        self.externalIDs = externalIDs
        self.loudnessUnified = loudnessUnified
    }

    public var isEmpty: Bool { values.isEmpty && artwork == nil && externalIDs.isEmpty && loudnessUnified == nil }
}

public struct EntityEditOutcome: Sendable, Equatable {
    /// The entity the edited one now is: itself, or the one it merged into.
    public var id: String
    public var merged: Bool
}

/// Renames and merges (design §5.3, v1 `applyArtistEdits` /
/// `applyAlbumEdits`). A rename to a name another entity already has merges
/// the edited one into it: the edited entity's values win field by field,
/// the other's fill the gaps, and the edited entity is removed. Tracks get
/// the new name as their own user value, so a later rescan keeps it.
extension LibraryStore {
    /// Renames the artist when `name` differs, then applies `edit` to the
    /// artist it now is. An empty name keeps the old one.
    @discardableResult
    public func applyArtistEdit(_ id: String, name: String? = nil, _ edit: EntityEdit = EntityEdit(),
                                at time: Int64 = LibraryStore.nowMs()) async throws -> EntityEditOutcome {
        let outcome = Mutex(EntityEditOutcome(id: id, merged: false))
        _ = try await perform(now: time) { db, context in
            guard try Bool.fetchOne(db, sql: "SELECT 1 FROM artist WHERE id = ?", arguments: [id]) == true else {
                throw CommandError.notFound(id)
            }
            var result = EntityEditOutcome(id: id, merged: false)
            if let name { result = try self.renameArtist(db, id, to: name, context: &context) }
            try self.putEntityEdit(db, .artist(result.id), edit, context: &context)
            outcome.withLock { $0 = result }
        }
        return outcome.withLock { $0 }
    }

    /// Retitles the album when `title` differs, then applies `edit` to the
    /// album it now is.
    @discardableResult
    public func applyAlbumEdit(_ id: String, title: String? = nil, _ edit: EntityEdit = EntityEdit(),
                               at time: Int64 = LibraryStore.nowMs()) async throws -> EntityEditOutcome {
        let outcome = Mutex(EntityEditOutcome(id: id, merged: false))
        _ = try await perform(now: time) { db, context in
            guard try Bool.fetchOne(db, sql: "SELECT 1 FROM album WHERE id = ?", arguments: [id]) == true else {
                throw CommandError.notFound(id)
            }
            var result = EntityEditOutcome(id: id, merged: false)
            if let title { result = try self.renameAlbum(db, id, to: title, context: &context) }
            try self.putEntityEdit(db, .album(result.id), edit, context: &context)
            outcome.withLock { $0 = result }
        }
        return outcome.withLock { $0 }
    }

    /// The catalog's order for an album: its
    /// custom order, made the album's sort, and the catalog positions the
    /// rows show. Tracks outside the album are ignored.
    @discardableResult
    public func setAlbumCatalogOrder(_ albumID: String, order: [String], numbers: [String: Int]) async throws -> LibraryChangeBatch? {
        try await perform { db, context in
            let members = Set(try String.fetchAll(db, sql: "SELECT id FROM track WHERE album_id = ?", arguments: [albumID]))
            guard !members.isEmpty else { throw CommandError.notFound(albumID) }
            let scope = OrderScope.album(albumID)
            try self.putCustomOrder(db, scope, items: order.filter(members.contains), context: &context)
            try self.putSortChoice(db, scope, sortKey: Self.customKey, ascending: true, context: &context)
            let wanted = numbers.filter { members.contains($0.key) }
            var current: [String: Int] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT track_id, number FROM album_track_number WHERE album_id = ?", arguments: [albumID]) {
                current[row["track_id"]] = row["number"]
            }
            guard current != wanted else { return }
            try db.execute(sql: "DELETE FROM album_track_number WHERE album_id = ?", arguments: [albumID])
            let statement = try db.makeStatement(sql: "INSERT INTO album_track_number (album_id, track_id, number) VALUES (?, ?, ?)")
            for (track, number) in wanted { try statement.execute(arguments: [albumID, track, number]) }
            try db.execute(sql: "UPDATE album SET updated_seq = ? WHERE id = ?", arguments: [context.seq, albumID])
            context.batch.albums.insert(albumID)
            context.batch.orders.insert(scope.key)
        }
    }

    // MARK: Values

    private func putEntityEdit(_ db: Database, _ owner: ResourceOwner, _ edit: EntityEdit, context: inout CommandContext) throws {
        let source = ValueSource.user(at: context.now)
        let (type, id) = (owner.type, owner.id)
        var changed = false
        for (field, value) in edit.values.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            changed = try putMetadata(db, type: type, id: id, field: field.rawValue, value: value, source: source) || changed
        }
        for (provider, value) in edit.externalIDs {
            let current = try String.fetchOne(db, sql: "SELECT value FROM entity_external_id WHERE owner_type = ? AND owner_id = ? AND provider = ?",
                                              arguments: [type, id, provider])
            guard current != value else { continue }
            if let value {
                try db.execute(sql: "INSERT OR REPLACE INTO entity_external_id (owner_type, owner_id, provider, value) VALUES (?, ?, ?, ?)",
                               arguments: [type, id, provider, value])
            } else {
                try db.execute(sql: "DELETE FROM entity_external_id WHERE owner_type = ? AND owner_id = ? AND provider = ?",
                               arguments: [type, id, provider])
            }
            changed = true
        }
        if case .album = owner, let unified = edit.loudnessUnified {
            let current = try Row.fetchOne(db, sql: "SELECT loudness_unified FROM album WHERE id = ?", arguments: [id])?["loudness_unified"] as Bool?
            if current != unified {
                try db.execute(sql: "UPDATE album SET loudness_unified = ? WHERE id = ?", arguments: [unified, id])
                changed = true
            }
        }
        if changed {
            if type == "album" {
                try applyAlbumFields(db, ids: [id], context: &context)
            } else {
                try db.execute(sql: "UPDATE artist SET updated_seq = ? WHERE id = ?", arguments: [context.seq, id])
                context.batch.artists.insert(id)
            }
        }
        if let artwork = edit.artwork {
            try putArtwork(db, owner, hash: artwork, source: source, context: &context)
        }
    }

    // MARK: Artists

    func renameArtist(_ db: Database, _ id: String, to name: String, context: inout CommandContext) throws -> EntityEditOutcome {
        let display = LibraryText.collapsedWhitespace(name)
        guard !display.isEmpty,
              let row = try Row.fetchOne(db, sql: "SELECT canonical_name, display_name FROM artist WHERE id = ?", arguments: [id])
        else { return EntityEditOutcome(id: id, merged: false) }
        let oldKey: String = row["canonical_name"]
        let newKey = LibraryText.normalizeArtist(display)
        guard display != row["display_name"] as String || newKey != oldKey else { return EntityEditOutcome(id: id, merged: false) }
        let target = newKey == oldKey ? nil : try String.fetchOne(db, sql: """
            SELECT id FROM artist WHERE canonical_name = ? AND id != ? ORDER BY disambiguation != '', created_at LIMIT 1
            """, arguments: [newKey, id])
        let destination = target ?? id
        try db.execute(sql: "UPDATE artist SET display_name = ?, sort_name = ?, updated_seq = ?, updated_at = ? WHERE id = ?",
                       arguments: [display, collation.key(display), context.seq, context.now, destination])
        if target == nil {
            try db.execute(sql: "UPDATE artist SET canonical_name = ? WHERE id = ?", arguments: [newKey, id])
        }
        context.batch.artists.insert(destination)

        // Albums the artist leads follow the new name.
        for album in try Row.fetchAll(db, sql: "SELECT id, canonical_key, artist_display FROM album WHERE primary_artist_canonical_name = ?",
                                      arguments: [oldKey]) {
            let albumID: String = album["id"]
            let key: String = album["canonical_key"]
            let newAlbumKey = LibraryText.renamedArtistAlbumKey(key, artist: newKey)
            let artistDisplay = LibraryText.replacingArtistComponent(in: album["artist_display"], matching: oldKey, with: display)
            if newAlbumKey != key,
               let other = try String.fetchOne(db, sql: "SELECT id FROM album WHERE canonical_key = ? AND id != ?", arguments: [newAlbumKey, albumID]) {
                try mergeAlbum(db, albumID, into: other, context: &context)
            } else {
                try db.execute(sql: """
                    UPDATE album SET canonical_key = ?, primary_artist_canonical_name = ?, artist_display = ?, artist_sort = ?, updated_seq = ?
                    WHERE id = ?
                    """, arguments: [newAlbumKey, newKey, artistDisplay, collation.key(artistDisplay), context.seq, albumID])
                context.batch.albums.insert(albumID)
            }
            if newAlbumKey != key { try rekeyAssignments(db, from: key, to: newAlbumKey, context: &context) }
        }

        // The tracks credit the new name; album artists named the same follow.
        let tracks = try Row.fetchAll(db, sql: """
            SELECT id, artist_display, album_artist_display FROM track
            WHERE id IN (SELECT track_id FROM track_artist WHERE artist_id = ?)
               OR album_id IN (SELECT id FROM album WHERE primary_artist_canonical_name = ?)
            """, arguments: [id, newKey])
        for track in tracks {
            var values: [MetadataField: FieldValue?] = [:]
            let artist: String = track["artist_display"]
            let renamed = LibraryText.replacingArtistComponent(in: artist, matching: oldKey, with: display)
            if renamed != artist { values[.artist] = .some(.text(renamed)) }
            if let albumArtist = track["album_artist_display"] as String? {
                let renamedAlbumArtist = LibraryText.replacingArtistComponent(in: albumArtist, matching: oldKey, with: display)
                if renamedAlbumArtist != albumArtist { values[.albumArtist] = .some(.text(renamedAlbumArtist)) }
            }
            if !values.isEmpty { try putUserValues(db, ids: [track["id"]], values: values, context: &context) }
        }

        guard let target else { return EntityEditOutcome(id: id, merged: false) }
        let moved = try String.fetchAll(db, sql: "UPDATE track_artist SET artist_id = ? WHERE artist_id = ? RETURNING track_id",
                                        arguments: [target, id])
        for track in Set(moved) { context.trackUpdated(track, [.membership]) }
        try mergeEntity(db, type: "artist", id, into: target, context: &context)
        try db.execute(sql: "DELETE FROM artist WHERE id = ?", arguments: [id])
        try context.tombstone(db, "artist", id)
        context.batch.artists.formUnion([id, target])
        return EntityEditOutcome(id: target, merged: true)
    }

    // MARK: Albums

    func renameAlbum(_ db: Database, _ id: String, to title: String, context: inout CommandContext) throws -> EntityEditOutcome {
        let display = LibraryText.collapsedWhitespace(title)
        guard !display.isEmpty,
              let row = try Row.fetchOne(db, sql: "SELECT canonical_key, display_title FROM album WHERE id = ?", arguments: [id])
        else { return EntityEditOutcome(id: id, merged: false) }
        let key: String = row["canonical_key"]
        let newKey = LibraryText.retitledAlbumKey(key, title: display)
        let newTitle = LibraryText.canonicalAlbumTitle(display)
        guard newTitle != row["display_title"] as String || newKey != key else { return EntityEditOutcome(id: id, merged: false) }
        let target = newKey == key ? nil : try String.fetchOne(db, sql: "SELECT id FROM album WHERE canonical_key = ? AND id != ?",
                                                                 arguments: [newKey, id])
        if target == nil {
            try db.execute(sql: "UPDATE album SET canonical_key = ? WHERE id = ?", arguments: [newKey, id])
        }
        let destination = target ?? id
        try db.execute(sql: "UPDATE album SET display_title = ?, title_sort = ?, updated_seq = ?, updated_at = ? WHERE id = ?",
                       arguments: [newTitle, collation.key(newTitle), context.seq, context.now, destination])
        context.batch.albums.insert(destination)

        // Each track takes the title and stays assigned to this album, so
        // placement keeps it here rather than regrouping it (rule 1).
        let tracks = try String.fetchAll(db, sql: "SELECT id FROM track WHERE album_id = ?", arguments: [id])
        try putUserValues(db, ids: tracks, values: [.album: .some(.text(display)), .albumGroupKey: .some(.text(newKey))], context: &context)
        if newKey != key { try rekeyAssignments(db, from: key, to: newKey, context: &context) }

        guard let target else { return EntityEditOutcome(id: id, merged: false) }
        try mergeAlbum(db, id, into: target, context: &context)
        return EntityEditOutcome(id: target, merged: true)
    }

    private func mergeAlbum(_ db: Database, _ id: String, into target: String, context: inout CommandContext) throws {
        let moved = try String.fetchAll(db, sql: "UPDATE track SET album_id = ?, updated_seq = ? WHERE album_id = ? RETURNING id",
                                        arguments: [target, context.seq, id])
        for track in moved { context.trackUpdated(track, [.membership]) }
        try db.execute(sql: """
            UPDATE album SET loudness_unified = coalesce((SELECT loudness_unified FROM album WHERE id = ?), loudness_unified) WHERE id = ?
            """, arguments: [id, target])
        try mergeEntity(db, type: "album", id, into: target, context: &context)
        try db.execute(sql: "DELETE FROM album WHERE id = ?", arguments: [id])
        try context.tombstone(db, "album", id)
        context.batch.albums.formUnion([id, target])
        try applyAlbumFields(db, ids: [target], context: &context)
    }

    /// The user's drag assignments to a renamed album follow its key.
    private func rekeyAssignments(_ db: Database, from key: String, to newKey: String, context: inout CommandContext) throws {
        let tracks = try String.fetchAll(db, sql: """
            UPDATE metadata_value SET value = ? WHERE entity_type = 'track' AND field = 'albumGroupKey' AND value = ? RETURNING entity_id
            """, arguments: [newKey, key])
        for track in tracks { context.trackUpdated(track, [.sources]) }
    }

    // MARK: Merging

    /// Moves what describes `id` to `target`: values field by field (the
    /// merged entity's win), artwork and motion links by role, lookup IDs by
    /// provider, and its places in custom orders.
    private func mergeEntity(_ db: Database, type: String, _ id: String, into target: String, context: inout CommandContext) throws {
        for field in try String.fetchAll(db, sql: "SELECT DISTINCT field FROM metadata_value WHERE entity_type = ? AND entity_id = ?",
                                         arguments: [type, id]) {
            try db.execute(sql: "DELETE FROM metadata_value WHERE entity_type = ? AND entity_id = ? AND field = ?", arguments: [type, target, field])
        }
        try db.execute(sql: "UPDATE metadata_value SET entity_id = ? WHERE entity_type = ? AND entity_id = ?", arguments: [target, type, id])

        for role in try String.fetchAll(db, sql: "SELECT role FROM resource_link WHERE owner_type = ? AND owner_id = ?", arguments: [type, id]) {
            let released = try String.fetchAll(db, sql: """
                DELETE FROM resource_link WHERE owner_type = ? AND owner_id = ? AND role = ? RETURNING coalesce(resource_hash, '')
                """, arguments: [type, target, role])
            for hash in released where !hash.isEmpty { try Self.releaseResource(db, hash, now: context.now) }
        }
        try db.execute(sql: "UPDATE resource_link SET owner_id = ? WHERE owner_type = ? AND owner_id = ?", arguments: [target, type, id])
        if type == "album" {
            try db.execute(sql: """
                DELETE FROM motion_link WHERE owner_type = 'album' AND owner_id = ?
                  AND variant IN (SELECT variant FROM motion_link WHERE owner_type = 'album' AND owner_id = ?)
                """, arguments: [target, id])
            try db.execute(sql: "UPDATE motion_link SET owner_id = ? WHERE owner_type = 'album' AND owner_id = ?", arguments: [target, id])
        }
        try db.execute(sql: """
            DELETE FROM entity_external_id WHERE owner_type = ? AND owner_id = ?
              AND provider IN (SELECT provider FROM entity_external_id WHERE owner_type = ? AND owner_id = ?)
            """, arguments: [type, target, type, id])
        try db.execute(sql: "UPDATE entity_external_id SET owner_id = ? WHERE owner_type = ? AND owner_id = ?", arguments: [target, type, id])

        // Its place in the artist or album list.
        try db.execute(sql: "UPDATE OR IGNORE collection_custom_position SET item_id = ? WHERE item_id = ?", arguments: [target, id])
        try db.execute(sql: "DELETE FROM collection_custom_position WHERE item_id = ?", arguments: [id])
        // Its own track order, unless the target has one; stored ascending
        // until the target's direction is known.
        if try Self.isCustomReversed(db, OrderScope(type: type, id: id)) {
            try reverseCustomOrder(db, OrderScope(type: type, id: id), context: &context)
        }
        let targetOrdered = try Bool.fetchOne(db, sql: "SELECT 1 FROM collection_custom_position WHERE scope_type = ? AND scope_id = ? LIMIT 1",
                                              arguments: [type, target]) ?? false
        if !targetOrdered {
            try db.execute(sql: "UPDATE collection_custom_position SET scope_id = ? WHERE scope_type = ? AND scope_id = ?", arguments: [target, type, id])
        }
        try db.execute(sql: "DELETE FROM collection_custom_position WHERE scope_type = ? AND scope_id = ?", arguments: [type, id])
        try db.execute(sql: "UPDATE OR IGNORE collection_order SET scope_id = ? WHERE scope_type = ? AND scope_id = ?", arguments: [target, type, id])
        try db.execute(sql: "DELETE FROM collection_order WHERE scope_type = ? AND scope_id = ?", arguments: [type, id])
        if !targetOrdered, try Self.isCustomReversed(db, OrderScope(type: type, id: target)) {
            try reverseCustomOrder(db, OrderScope(type: type, id: target), context: &context)
        }
        context.batch.orders.formUnion([OrderScope(type: type, id: target).key, OrderScope(type: type, id: id).key])
        context.batch.resources.insert(target)
    }
}

extension LibraryText {
    /// v1 `replacingArtistComponent`: the credited name that matches
    /// `canonicalName` becomes `replacement`; the separators stay.
    static func replacingArtistComponent(in value: String, matching canonicalName: String, with replacement: String) -> String {
        let replacement = displayArtist(replacement)
        let matches = artistSplitPattern.matches(in: value, range: NSRange(value.startIndex..., in: value))
        guard !matches.isEmpty else {
            return artistComponents(value).contains { $0.canonicalName == canonicalName } ? replacement : value
        }
        var replaced = false
        func segment(_ text: Substring) -> String {
            let component = collapsedArtistComponent(String(text))
            guard !component.isEmpty, normalizeArtist(component) == canonicalName else { return String(text) }
            replaced = true
            guard let start = text.firstIndex(where: { !$0.isWhitespace }),
                  let end = text.lastIndex(where: { !$0.isWhitespace }) else { return replacement }
            return String(text[..<start]) + replacement + String(text[text.index(after: end)...])
        }
        var result = ""
        var cursor = value.startIndex
        for match in matches {
            guard let range = Range(match.range, in: value) else { continue }
            result += segment(value[cursor..<range.lowerBound])
            result += value[range]
            cursor = range.upperBound
        }
        result += segment(value[cursor...])
        return replaced ? result : value
    }

    /// v1 `retitledAlbumKey`: a new title, the same disambiguation.
    static func retitledAlbumKey(_ key: String, title: String) -> String {
        normalizedAlbumKey(title) + key.dropFirst(titleKey(ofGroupKey: key).count)
    }

    /// v1 `renamedArtistAlbumKey`: only an artist-cluster key names the artist.
    static func renamedArtistAlbumKey(_ key: String, artist: String) -> String {
        guard let range = key.range(of: "•artistcluster:") else { return key }
        return key[..<range.upperBound] + artist
    }
}
