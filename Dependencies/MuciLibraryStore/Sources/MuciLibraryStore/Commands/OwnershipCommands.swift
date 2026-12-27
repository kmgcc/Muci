import Foundation
import GRDB
import Synchronization

/// What a drag of tracks onto an album or artist did (v1
/// `LibraryTrackDropOutcome`): tracks that changed, tracks already there,
/// and IDs that are no longer in the library.
public struct AssignmentOutcome: Sendable, Equatable {
    public var changed = 0
    public var unchanged = 0
    public var missing = 0
    /// Not on the server the playlist belongs to.
    public var elsewhere = 0

    public init(changed: Int = 0, unchanged: Int = 0, missing: Int = 0, elsewhere: Int = 0) {
        self.changed = changed
        self.unchanged = unchanged
        self.missing = missing
        self.elsewhere = elsewhere
    }
}

/// Drag assignment: the user moves tracks to an
/// album or an artist. Both are user metadata, so a rescan keeps them.
extension LibraryStore {
    /// Puts tracks in this album: its title and album artist become theirs,
    /// and the album's key pins them to it even when another album has the
    /// same title (design §5.3 rule 1).
    public func assignTracks(_ ids: [String], toAlbum albumID: String, at time: Int64 = LibraryStore.nowMs()) async throws -> AssignmentOutcome {
        let outcome = Mutex(AssignmentOutcome())
        _ = try await perform(now: time) { db, context in
            guard let album = try Row.fetchOne(db, sql: "SELECT canonical_key, display_title, artist_display FROM album WHERE id = ?",
                                               arguments: [albumID]) else { throw CommandError.notFound(albumID) }
            let title: String = album["display_title"]
            let artist: String = album["artist_display"]
            let values: [MetadataField: FieldValue?] = [
                .album: .text(title),
                .albumArtist: artist.isEmpty ? nil : .text(artist),
                .albumGroupKey: .text(album["canonical_key"]),
            ]
            let current = try self.ownership(db, ids)
            var result = AssignmentOutcome(missing: Set(ids).count - current.count)
            let moving = current.filter { $0.value.albumID != albumID }.map(\.key)
            result.unchanged = current.count - moving.count
            try self.putUserValues(db, ids: moving, values: values, context: &context)
            result.changed = moving.count
            outcome.withLock { $0 = result }
        }
        return outcome.withLock { $0 }
    }

    /// Credits tracks to this artist alone (v1 replaces the artist string).
    public func assignTracks(_ ids: [String], toArtist artistID: String, at time: Int64 = LibraryStore.nowMs()) async throws -> AssignmentOutcome {
        let outcome = Mutex(AssignmentOutcome())
        _ = try await perform(now: time) { db, context in
            guard let name = try String.fetchOne(db, sql: "SELECT display_name FROM artist WHERE id = ?", arguments: [artistID]) else {
                throw CommandError.notFound(artistID)
            }
            let current = try self.ownership(db, ids)
            var result = AssignmentOutcome(missing: Set(ids).count - current.count)
            let moving = current.filter { $0.value.artistDisplay != name }.map(\.key)
            result.unchanged = current.count - moving.count
            try self.putUserValues(db, ids: moving, values: [.artist: .text(name)], context: &context)
            result.changed = moving.count
            outcome.withLock { $0 = result }
        }
        return outcome.withLock { $0 }
    }

    private func ownership(_ db: Database, _ ids: [String]) throws -> [String: (albumID: String?, artistDisplay: String)] {
        var owners: [String: (albumID: String?, artistDisplay: String)] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT id, album_id, artist_display FROM track WHERE id IN (SELECT value FROM json_each(?))",
                                    arguments: [EffectiveMetadata.jsonArray(ids)]) {
            owners[row["id"]] = (row["album_id"], row["artist_display"])
        }
        return owners
    }

    /// `setTrackMetadata`'s body for a user source inside another command.
    func putUserValues(_ db: Database, ids: [String], values: [MetadataField: FieldValue?], context: inout CommandContext) throws {
        guard !ids.isEmpty else { return }
        let source = ValueSource.user(at: context.now)
        var touched: Set<String> = []
        for id in ids {
            for (field, value) in values where try putMetadata(db, type: "track", id: id, field: field.rawValue, value: value, source: source) {
                touched.insert(field.rawValue)
                context.trackUpdated(id, [.sources])
            }
            if values[.artist] != nil {
                try db.execute(sql: "DELETE FROM metadata_value WHERE entity_type = 'track' AND entity_id = ? AND field = 'artistCredits' AND selected_by = 'user'",
                               arguments: [id])
            }
        }
        try applyTrackFields(db, ids: ids, touched: touched, context: &context)
    }
}
