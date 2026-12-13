import Foundation
import GRDB

/// One save of the track editor (v1 `saveTrackEdits`): metadata, lyrics,
/// artwork and lookup IDs, all the user's. Artwork content is stored first
/// (`storeArtwork`, design §7.2); the edit only links it.
public struct TrackEdit: Sendable {
    /// `nil` clears a field.
    public var values: [MetadataField: FieldValue?] = [:]
    /// Per format: the text, or `nil` for "no lyrics in this format".
    public var lyrics: [LyricsFormat: String?] = [:]
    /// `.some(nil)`: the user removed the artwork.
    public var artwork: String??
    /// Per provider ("qqmusic"): the matched ID, or `nil` to forget it.
    public var externalIDs: [String: String?] = [:]

    public init(values: [MetadataField: FieldValue?] = [:], lyrics: [LyricsFormat: String?] = [:],
                artwork: String?? = nil, externalIDs: [String: String?] = [:]) {
        self.values = values
        self.lyrics = lyrics
        self.artwork = artwork
        self.externalIDs = externalIDs
    }

    public var isEmpty: Bool { values.isEmpty && lyrics.isEmpty && artwork == nil && externalIDs.isEmpty }
}

extension LibraryStore {
    /// Applies one editor save to these tracks in one transaction: a batch
    /// edit writes the same values to each.
    @discardableResult
    public func applyTrackEdit(_ ids: [String], _ edit: TrackEdit, at time: Int64 = LibraryStore.nowMs()) async throws -> LibraryChangeBatch? {
        guard !ids.isEmpty, !edit.isEmpty else { return nil }
        return try await perform(now: time) { db, context in
            let known = try self.existingTracks(db, ids)
            let targets = ids.filter { known.contains($0) }
            try self.putUserValues(db, ids: targets, values: edit.values, context: &context)
            let source = ValueSource.user(at: context.now)
            for id in targets {
                for (format, text) in edit.lyrics.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
                    try self.putLyrics(db, id, format: format, text: text, source: source, context: &context)
                }
                if let artwork = edit.artwork {
                    try self.putArtwork(db, .track(id), hash: artwork, source: source, context: &context)
                }
                for (provider, value) in edit.externalIDs {
                    let current = try String.fetchOne(db, sql: "SELECT value FROM track_external_id WHERE owner_id = ? AND provider = ?",
                                                      arguments: [id, provider])
                    guard current != value else { continue }
                    if let value {
                        try db.execute(sql: "INSERT OR REPLACE INTO track_external_id (owner_id, provider, value) VALUES (?, ?, ?)",
                                       arguments: [id, provider, value])
                    } else {
                        try db.execute(sql: "DELETE FROM track_external_id WHERE owner_id = ? AND provider = ?", arguments: [id, provider])
                    }
                    context.trackUpdated(id, [.sources])
                }
            }
        }
    }
}
