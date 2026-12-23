import Foundation
import GRDB

/// design §5.3 (D9): after migration the library is never regrouped as a
/// whole. When a track's album-deciding fields change, only that track is
/// placed again, by v1's grouping evidence in v1's order:
///
/// 1. the user's drag assignment (`albumGroupKey`) for this album title;
/// 2. the unknown album for an empty or placeholder title;
/// 3. a MusicBrainz release ID that already names an album;
/// 4. a compilation joins the title's undisambiguated album;
/// 5. an album artist: the album keyed by it, else a same-title album whose
///    primary artist it is, else a new album keyed by it when the title's
///    album belongs to someone else (v1 splits same titles by album artist);
/// 6. no album artist: the track artist's cluster album, a same-title album
///    of that artist, else the title's undisambiguated album (v1 keeps
///    same-title tracks together without album-artist evidence);
/// 7. otherwise a new album.
extension LibraryStore {
    func placeInAlbum(_ db: Database, trackID: String, columns: TrackColumns, values: [String: [EffectiveMetadata.Candidate]],
                      current: String?, context: inout CommandContext) throws -> String? {
        func pick(_ field: String) -> DatabaseValue? { EffectiveMetadata.choose(values[field] ?? []) }
        let base = LibraryText.normalizedAlbumKey(columns.album)
        let albums = try Row.fetchAll(db, sql: """
            SELECT id, canonical_key, primary_artist_canonical_name FROM album
            WHERE canonical_key = ? OR substr(canonical_key, 1, length(?) + 1) = ? || '•'
            """, arguments: [base, base, base])
            .map { (id: $0["id"] as String, key: $0["canonical_key"] as String, artist: $0["primary_artist_canonical_name"] as String) }
            .filter { LibraryText.titleKey(ofGroupKey: $0.key) == base }
        func byKey(_ key: String) -> String? { albums.first { $0.key == key }?.id }

        if let assigned = EffectiveMetadata.text(pick("albumGroupKey")), LibraryText.titleKey(ofGroupKey: assigned) == base,
           let id = byKey(assigned) { return id }
        if base == LibraryText.normalizedAlbumKey(nil) {
            return try byKey(base) ?? createAlbum(db, key: base, columns: columns, artistKey: nil, context: &context)
        }
        if let mbid = EffectiveMetadata.text(pick("musicBrainzReleaseID"))?.trimmingCharacters(in: .whitespacesAndNewlines), !mbid.isEmpty,
           let id = byKey("\(base)•mbid:\(mbid)") ?? byKey("\(base)•mbid:\(mbid.lowercased())") { return id }
        let compilation = EffectiveMetadata.flag(pick("compilation")) == true
        if compilation, let id = byKey(base) { return id }

        let albumArtist = LibraryText.normalizedNonUnknownArtist(columns.albumArtist)
        let cluster = LibraryText.primaryArtistClusterKey(columns.artist)
        if let albumArtist {
            if let id = byKey("\(base)•albumartist:\(albumArtist)") ?? albums.first(where: { $0.artist == albumArtist })?.id { return id }
            if let plain = albums.first(where: { $0.key == base }), plain.artist.isEmpty { return plain.id }
            let key = byKey(base) == nil ? base : "\(base)•albumartist:\(albumArtist)"
            return try createAlbum(db, key: key, columns: columns, artistKey: albumArtist, context: &context)
        }
        if let cluster, let id = byKey("\(base)•artistcluster:\(cluster)") ?? albums.first(where: { $0.artist == cluster })?.id { return id }
        if let id = byKey(base) { return id }
        let key = albums.isEmpty ? base : "\(base)•artistcluster:\(cluster ?? LibraryText.normalizeArtist(nil))"
        return try byKey(key) ?? createAlbum(db, key: key, columns: columns, artistKey: cluster, context: &context)
    }

    private func createAlbum(_ db: Database, key: String, columns: TrackColumns, artistKey: String?,
                             context: inout CommandContext) throws -> String {
        let id = UUID().uuidString
        let title = LibraryText.canonicalAlbumTitle(columns.album)
        let artist = columns.albumArtist.flatMap { LibraryText.collapsedWhitespace($0).isEmpty ? nil : LibraryText.collapsedWhitespace($0) }
            ?? LibraryText.artistComponents(columns.artist).first?.displayName ?? ""
        try db.execute(sql: """
            INSERT INTO album (id, canonical_key, display_title, artist_display, primary_artist_canonical_name, title_sort, artist_sort,
                               updated_seq, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [id, key, title, artist, artistKey ?? "", collation.key(title), collation.key(artist), context.seq, context.now, context.now])
        context.batch.albums.insert(id)
        return id
    }
}
