import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// design §8.1 F, G: collection lists in v1's order, and the sort choices
/// a track list opens with.
@Suite struct CollectionTests {
    typealias Fixture = CommandTests.Fixture

    private func plays(_ f: Fixture, _ counts: [String: Int]) async throws {
        try await f.store.updateStats(Array(counts.keys)) { id, stats in stats.playCount = counts[id] ?? 0 }
    }

    @Test func albumsSortLikeV1() async throws {
        let f = try Fixture()
        let a1 = try await f.track("1", artist: "Zed", album: "Beta")
        let a2 = try await f.track("2", artist: "Zed", album: "Beta")
        let b1 = try await f.track("3", artist: "Amy", album: "Alpha")
        let c1 = try await f.track("4", artist: "Kim", album: "Gamma")
        try await plays(f, [b1: 3, c1: 1])
        let album = { (id: String) throws -> String in try #require(try f.column("SELECT album_id FROM track WHERE id = ?", [id])) }
        let (beta, alpha, gamma) = (try album(a1), try album(b1), try album(c1))

        #expect(try f.store.albums(sortedBy: .title, ascending: true).value.map(\.id) == [alpha, beta, gamma])
        #expect(try f.store.albums(sortedBy: .title, ascending: false).value.map(\.id) == [gamma, beta, alpha])
        #expect(try f.store.albums(sortedBy: .artist, ascending: true).value.map(\.id) == [alpha, gamma, beta])
        // Ties fall back to the title, ascending, whatever the direction.
        #expect(try f.store.albums(sortedBy: .trackCount, ascending: false).value.map(\.id) == [beta, alpha, gamma])
        // The direction applies to play totals too; albums never played count as none.
        #expect(try f.store.albums(sortedBy: .playCountTotal, ascending: false).value.map(\.id) == [alpha, gamma, beta])
        #expect(try f.store.albums(sortedBy: .playCountTotal, ascending: true).value.map(\.id) == [beta, gamma, alpha])
        let quiet = try await f.store.createPlaylist(name: "A quiet", trackIDs: [a1])
        let loud = try await f.store.createPlaylist(name: "B loud", trackIDs: [b1])
        #expect(try f.store.playlists(sortedBy: .playCountTotal, ascending: false).value.map(\.id) == [loud, quiet])
        #expect(try f.store.playlists(sortedBy: .playCountTotal, ascending: true).value.map(\.id) == [quiet, loud])

        let rows = try f.store.albums(sortedBy: .title, ascending: true).value
        #expect(rows.first { $0.id == beta }?.trackCount == 2)
        #expect(rows.first { $0.id == beta }?.durationMs == 2000)
        #expect(rows.first { $0.id == beta }?.artist == "Zed")
        #expect(rows.first { $0.id == alpha }?.plays == AggregateMetric(value: 3, hasData: true))
        _ = a2
    }

    @Test func artistsApplyTheDirectionToPlayTotals() async throws {
        let f = try Fixture()
        let a = try await f.track("1", artist: "Amy", album: "X")
        let b = try await f.track("2", artist: "Bob", album: "Y")
        _ = try await f.track("3", artist: "Cat", album: "Z")
        try await plays(f, [a: 5, b: 2])
        let names = { (sort: ArtistSort, ascending: Bool) throws -> [String] in
            try f.store.artists(sortedBy: sort, ascending: ascending).value.map(\.name)
        }
        #expect(try names(.playCountTotal, false) == ["Amy", "Bob", "Cat"])
        // v1 `compareArtists`: ascending puts the artist without plays first.
        #expect(try names(.playCountTotal, true) == ["Cat", "Bob", "Amy"])
        #expect(try names(.name, true) == ["Amy", "Bob", "Cat"])
    }

    @Test func artworkFallsBackToATrackAndPlaylistsFollowTheirMode() async throws {
        let f = try Fixture()
        let t = try await f.track("1", artist: "A", album: "Al")
        let albumID: String = try #require(try f.column("SELECT album_id FROM track WHERE id = ?", [t]))
        let trackCover = try f.store.storeArtwork(data: ResourceCommandTests.png(width: 4, height: 4, seed: 1), ext: "png")
        try await f.store.setArtwork(.track(t), hash: trackCover, source: .embedded(at: 1))
        #expect(try f.store.albums(sortedBy: .title, ascending: true).value.first?.artworkHash == trackCover)

        let albumCover = try f.store.storeArtwork(data: ResourceCommandTests.png(width: 4, height: 4, seed: 2), ext: "png")
        try await f.store.setArtwork(.album(albumID), hash: albumCover, source: .user(at: 2))
        #expect(try f.store.albums(sortedBy: .title, ascending: true).value.first?.artworkHash == albumCover)

        let playlist = try await f.store.createPlaylist(name: "P")
        try await f.store.addToPlaylist(playlist, trackIDs: [t])
        try await f.store.setArtwork(.playlist(playlist), hash: albumCover, source: .user(at: 3))
        try await f.store.setArtwork(.playlist(playlist), hash: trackCover, source: .generated(at: 4))
        let row = try #require(try f.store.playlists(sortedBy: .name, ascending: true).value.first)
        #expect(row.trackCount == 1)
        #expect(row.artworkHash == albumCover)

        // The page header shows the same cover, as its file, and the description.
        try await f.store.pool.write { db in try db.execute(sql: "UPDATE playlist SET description = 'Notes'") }
        let detail = try #require(try f.store.playlistDetail(playlist).value)
        #expect(detail.name == "P")
        #expect(detail.description == "Notes")
        #expect(detail.trackCount == 1)
        #expect(detail.durationMs == 1000)
        #expect(detail.artwork?.hash == albumCover)
        #expect(try f.store.playlists(sortedBy: .name, ascending: true).value.first?.description == "Notes")
        #expect(try f.store.playlistDetail("missing").value == nil)
    }

    @Test func artworkChangesStampTheEntryUpdateTime() async throws {
        let f = try Fixture()
        let t = try await f.track("1", artist: "A", album: "Al")
        let albumID: String = try #require(try f.column("SELECT album_id FROM track WHERE id = ?", [t]))
        try await f.store.pool.write { db in try db.execute(sql: "UPDATE album SET updated_at = 5") }
        let video = f.root.appendingPathComponent("loop.mov")
        try Data("video".utf8).write(to: video)
        let motion = try f.store.storeMotionFile(at: video)
        try await f.store.setMotionArtwork(.album(albumID), variant: "square", hash: motion, source: .network(provider: "appleWeb", at: 1))
        #expect(try f.store.albums(sortedBy: .updatedAt, ascending: false).value.first?.updatedAt == 5)

        let cover = try f.store.storeArtwork(data: ResourceCommandTests.png(width: 4, height: 4, seed: 1), ext: "png")
        try await f.store.setArtwork(.album(albumID), hash: cover, source: .user(at: 2))
        #expect((try f.store.albums(sortedBy: .updatedAt, ascending: false).value.first?.updatedAt ?? 0) > 5)
    }

    @Test func customOrderPutsSavedPositionsFirst() async throws {
        let f = try Fixture()
        let x = try await f.store.createPlaylist(name: "X")
        let y = try await f.store.createPlaylist(name: "Y")
        let z = try await f.store.createPlaylist(name: "Z")
        try await f.store.setCustomOrder(.allPlaylists, itemIDs: [z, x])
        #expect(try f.store.playlists(sortedBy: .custom, ascending: true).value.map(\.id) == [z, x, y])
        #expect(try f.store.playlists(sortedBy: .name, ascending: false).value.map(\.id) == [z, y, x])

        let dependency = ChangeDependency(collections: [.playlists], orders: [.allPlaylists])
        let reordered = try #require(try await f.store.setCustomOrder(.allPlaylists, itemIDs: [x, z]))
        #expect(dependency.collectionsAffected(by: reordered))
        let resorted = try #require(try await f.store.setCollectionOrder(.allPlaylists, sortKey: "createdAt", ascending: true))
        #expect(dependency.collectionsAffected(by: resorted))
        let elsewhere = try #require(try await f.store.setCollectionOrder(.allAlbums, sortKey: "title", ascending: true))
        #expect(!dependency.collectionsAffected(by: elsewhere))
    }

    @Test func trackListsOpenInTheirSavedOrderOrTheAllSongsOne() async throws {
        let f = try Fixture()
        let t = try await f.track("1", artist: "A", album: "Al")
        let album: String = try #require(try f.column("SELECT album_id FROM track WHERE id = ?", [t]))
        let playlist = try await f.store.createPlaylist(name: "P")

        // Nothing saved: imported, newest first.
        #expect(try f.store.trackOrder(for: .all) == TrackOrder(sort: .importedAt, ascending: false))
        #expect(try f.store.trackOrder(for: .album(album)) == TrackOrder(sort: .importedAt, ascending: false))

        try await f.store.setCollectionOrder(.allSongs, sortKey: "title", ascending: true)
        #expect(try f.store.trackOrder(for: .album(album)) == TrackOrder(sort: .title, ascending: true))

        // A custom choice needs saved positions, except in a playlist.
        try await f.store.pool.write { db in
            try db.execute(sql: "INSERT INTO collection_order (scope_type, scope_id, sort_key, sort_order) VALUES ('album', ?, 'custom', 'ascending')", arguments: [album])
        }
        #expect(try f.store.trackOrder(for: .album(album)) == TrackOrder(sort: .title, ascending: true))
        try await f.store.setCollectionOrder(.album(album), sortKey: "custom", ascending: true)
        #expect(try f.store.customOrder(.album(album)) == [t])
        #expect(try f.store.trackOrder(for: .album(album)) == TrackOrder(sort: .custom, ascending: true))
        try await f.store.setCollectionOrder(.playlist(playlist), sortKey: "custom", ascending: true)
        #expect(try f.store.trackOrder(for: .playlist(playlist)) == TrackOrder(sort: .custom, ascending: true))

        // All Songs never opens in a custom order.
        try await f.store.setCollectionOrder(.allSongs, sortKey: "custom", ascending: false)
        #expect(try f.store.trackOrder(for: .all) == TrackOrder(sort: .importedAt, ascending: false))
    }

    /// What a playlist's page shows.
    private func shown(_ f: Fixture, _ scope: TrackScope) throws -> [String] {
        let order = try f.store.trackOrder(for: scope)
        return try f.store.trackIDs(scope: scope, sort: order.sort, ascending: order.ascending).value
    }

    @Test func aPlaylistsCustomOrderFollowsItsDirection() async throws {
        let f = try Fixture()
        let a = try await f.track("A"), b = try await f.track("B"), c = try await f.track("C"), d = try await f.track("D"), e = try await f.track("E")
        let id = try await f.store.createPlaylist(name: "P", trackIDs: [b, a, c])
        let list = TrackScope.playlist(id)
        func choose(_ key: String, _ ascending: Bool) async throws {
            try await f.store.setCollectionOrder(.playlist(id), sortKey: key, ascending: ascending)
        }

        // Choosing custom shows the arrangement in either direction; the
        // direction then turns it around.
        try await choose("title", false)
        #expect(try shown(f, list) == [c, b, a])
        try await choose("custom", false)
        #expect(try shown(f, list) == [b, a, c])
        try await choose("custom", true)
        #expect(try shown(f, list) == [c, a, b])
        try await choose("custom", false)
        #expect(try shown(f, list) == [b, a, c])

        // Another key and back keeps it.
        try await choose("title", true)
        #expect(try shown(f, list) == [a, b, c])
        #expect(try f.store.playlistTrackIDs(id) == [b, a, c])
        try await choose("custom", true)
        #expect(try shown(f, list) == [b, a, c])

        // A drag keeps the direction and what it shows; new songs go on top
        // descending, to the end ascending.
        try await choose("title", false)
        try await f.store.reorderPlaylist(id, trackIDs: [a, c, b], ascending: false)
        #expect(try f.store.trackOrder(for: list) == TrackOrder(sort: .custom, ascending: false))
        #expect(try shown(f, list) == [a, c, b])
        try await f.store.addToPlaylist(id, trackIDs: [d])
        #expect(try shown(f, list) == [d, a, c, b])
        #expect(try f.store.playlistTrackIDs(id) == [d, a, c, b])
        try await f.store.addToPlaylist(id, trackIDs: [e], at: 1)
        #expect(try shown(f, list) == [d, e, a, c, b])
        try await f.store.replacePlaylistTracks(id, with: [b, e, a])
        #expect(try shown(f, list) == [b, e, a])
        try await f.store.reorderPlaylist(id, trackIDs: [e, a, b])
        #expect(try shown(f, list) == [e, a, b])
        try await choose("custom", true)
        try await f.store.addToPlaylist(id, trackIDs: [c])
        #expect(try shown(f, list) == [b, a, e, c])
    }

    @Test func anAlbumOrArtistStartsItsCustomOrderFromWhatItShows() async throws {
        let f = try Fixture()
        let a = try await f.track("A", artist: "X", album: "Al"), b = try await f.track("B", artist: "X", album: "Al"), c = try await f.track("C", artist: "X", album: "Al")
        let album: String = try #require(try f.column("SELECT album_id FROM track WHERE id = ?", [a]))
        let artist: String = try #require(try f.column("SELECT artist_id FROM track_artist WHERE track_id = ?", [a]))
        for (scope, order) in [(TrackScope.album(album), OrderScope.album(album)), (.artist(artist), .artist(artist))] {
            try await f.store.setCollectionOrder(order, sortKey: "title", ascending: false)
            try await f.store.setCollectionOrder(order, sortKey: "custom", ascending: false)
            #expect(try f.store.trackOrder(for: scope) == TrackOrder(sort: .custom, ascending: false))
            #expect(try shown(f, scope) == [c, b, a])
            #expect(try f.store.customOrder(order) == [c, b, a])
            try await f.store.setCollectionOrder(order, sortKey: "custom", ascending: true)
            #expect(try shown(f, scope) == [a, b, c])
            try await f.store.setCustomOrder(order, itemIDs: [b, c, a], ascending: false)
            #expect(try shown(f, scope) == [b, c, a])
        }
        // A song that joins later: on top descending, last ascending.
        let d = try await f.track("D", artist: "X", album: "Al")
        #expect(try shown(f, .album(album)) == [d, b, c, a])
        try await f.store.setCollectionOrder(.album(album), sortKey: "custom", ascending: true)
        #expect(try shown(f, .album(album)) == [a, c, b, d])
    }

    @Test func anArtistsSongsAreNotSortedByArtist() async throws {
        let f = try Fixture()
        let b = try await f.track("B", artist: "X、Z"), a = try await f.track("A", artist: "Y、X")
        let artist: String = try #require(try f.column("SELECT artist_id FROM track_artist WHERE credited_name = 'X' LIMIT 1"))
        #expect(!TrackScope.artist(artist).sortKeys.contains(.artist))
        #expect(TrackScope.playlist("P").sortKeys == TrackSort.allCases)
        #expect(!TrackScope.all.sortKeys.contains(.custom))
        // The All Songs choice, then the page's own from an older version.
        try await f.store.setCollectionOrder(.allSongs, sortKey: "artist", ascending: true)
        #expect(try f.store.trackOrder(for: .artist(artist)) == TrackOrder(sort: .title, ascending: true))
        #expect(try f.store.trackOrder(for: .all) == TrackOrder(sort: .artist, ascending: true))
        try await f.store.setCollectionOrder(.artist(artist), sortKey: "artist", ascending: false)
        #expect(try f.store.trackOrder(for: .artist(artist)) == TrackOrder(sort: .title, ascending: false))
        #expect(try shown(f, .artist(artist)) == [b, a])
    }

    @Test func theAllPagesTurnTheirCustomOrderAround() async throws {
        let f = try Fixture()
        let x = try await f.store.createPlaylist(name: "X"), y = try await f.store.createPlaylist(name: "Y"), z = try await f.store.createPlaylist(name: "Z")
        func list() throws -> [String] {
            let order = try f.store.collectionOrder(.allPlaylists, as: PlaylistSort.self) ?? PlaylistSort.defaultOrder
            return try f.store.playlists(sortedBy: order.sort, ascending: order.ascending).value.map(\.id)
        }
        // By name, last first, until something else is chosen.
        #expect(try list() == [z, y, x])
        try await f.store.setCollectionOrder(.allPlaylists, sortKey: "custom", ascending: false)
        #expect(try list() == [z, y, x])
        try await f.store.setCollectionOrder(.allPlaylists, sortKey: "custom", ascending: true)
        #expect(try list() == [x, y, z])
        try await f.store.setCustomOrder(.allPlaylists, itemIDs: [y, z, x], ascending: true)
        try await f.store.setCollectionOrder(.allPlaylists, sortKey: "name", ascending: false)
        try await f.store.setCollectionOrder(.allPlaylists, sortKey: "custom", ascending: false)
        #expect(try list() == [y, z, x])
    }

    @Test func aSongLeadsToEveryArtistAndAlbumItBelongsTo() async throws {
        let f = try Fixture()
        let song = try await f.track("Song", artist: "X、Y", album: "Album")
        _ = try await f.track("Song", artist: "Y", album: "Single")
        _ = try await f.track("Song", artist: "Other", album: "Elsewhere")
        _ = try await f.track("Another", artist: "X", album: "Third")
        #expect(try f.store.trackArtists(song).map(\.name) == ["X", "Y"])
        #expect(try f.store.albumsHoldingSong(song).map(\.title) == ["Album", "Single"])
        #expect(try f.store.trackAlbumID(song) == f.store.albumsHoldingSong(song).first?.id)
        #expect(try f.store.albumsHoldingSong("missing").isEmpty)
    }

    @Test func aPlaylistsEntriesAreItsOnlyCustomOrder() async throws {
        let f = try Fixture()
        let a = try await f.track("A")
        let b = try await f.track("B")
        let c = try await f.track("C")
        let playlist = try await f.store.createPlaylist(name: "P")
        try await f.store.addToPlaylist(playlist, trackIDs: [a, b, c])
        #expect(try f.store.trackIDs(scope: .playlist(playlist), sort: .custom).value == [a, b, c])
        await #expect(throws: CommandError.self) { try await f.store.setCustomOrder(.playlist(playlist), itemIDs: [c, a]) }
        try await f.store.reorderPlaylist(playlist, trackIDs: [c, a, b], ascending: true)
        #expect(try f.store.trackIDs(scope: .playlist(playlist), sort: .custom).value == [c, a, b])
        #expect(try f.store.trackOrder(for: .playlist(playlist)) == TrackOrder(sort: .custom, ascending: true))
    }

    @Test func aPlaylistsAddedAtOrderUsesItsMembershipTime() async throws {
        let f = try Fixture()
        let a = try await f.track("A")
        let b = try await f.track("B")
        let playlist = try await f.store.createPlaylist(name: "P")
        try await f.store.addToPlaylist(playlist, trackIDs: [a, b])
        // The library timestamps and the playlist membership timestamps
        // disagree, so either answer is unambiguous.
        try await f.store.pool.write { db in
            try db.execute(sql: "UPDATE playlist_entry SET added_at = 200 WHERE playlist_id = ? AND track_id = ?", arguments: [playlist, a])
            try db.execute(sql: "UPDATE playlist_entry SET added_at = 100 WHERE playlist_id = ? AND track_id = ?", arguments: [playlist, b])
            try db.execute(sql: "UPDATE track SET added_at = 1000 WHERE id = ?", arguments: [a])
            try db.execute(sql: "UPDATE track SET added_at = 5000 WHERE id = ?", arguments: [b])
        }
        // Adding to a playlist: the earlier membership comes first ascending,
        // and the direction really changes the order.
        #expect(try f.store.trackIDs(scope: .playlist(playlist), sort: .addedAt, ascending: true).value == [b, a])
        #expect(try f.store.trackIDs(scope: .playlist(playlist), sort: .addedAt, ascending: false).value == [a, b])
        // Other lists still use when the song joined the library.
        #expect(try f.store.trackIDs(scope: .all, sort: .addedAt, ascending: true).value == [a, b])
        #expect(try f.store.trackIDs(scope: .all, sort: .addedAt, ascending: false).value == [b, a])
        // The predicate-based query (automation, filters) agrees with it.
        let filtered = TrackPredicate.all([.playlist(playlist)])
        #expect(try f.store.trackIDs(matching: filtered, orderedBy: [TrackOrdering(.addedAt)]).value == [b, a])
        #expect(try f.store.trackIDs(matching: filtered, orderedBy: [TrackOrdering(.addedAt, descending: true)]).value == [a, b])
        #expect(try f.store.trackIDs(matching: .all([]), orderedBy: [TrackOrdering(.addedAt)]).value == [a, b])
    }

    @Test func albumPageHeaderShowsItsFields() async throws {
        let f = try Fixture()
        let t1 = try await f.track("1", artist: "Zed", album: "Beta")
        _ = try await f.track("2", artist: "Zed", album: "Beta")
        let albumID: String = try #require(try f.column("SELECT album_id FROM track WHERE id = ?", [t1]))
        let artistID: String = try #require(try f.column("SELECT id FROM artist WHERE display_name = 'Zed'"))
        let cover = try f.store.storeArtwork(data: ResourceCommandTests.png(width: 4, height: 4, seed: 1), ext: "png")
        try await f.store.setArtwork(.track(t1), hash: cover, source: .embedded(at: 1))
        try await f.store.setAlbumMetadata([albumID], [
            .description: .text(" Notes "), "albumType": .text("EP"), .genreTags: .textList(["Pop", " ", "Rock"]),
            .releaseYear: .integer(2020),
        ], source: .user(at: 2))

        let detail = try #require(try f.store.albumDetail(albumID).value)
        #expect(detail.title == "Beta")
        #expect(detail.artist == "Zed")
        #expect(detail.artists.map(\.artistID) == [artistID])
        #expect(detail.year == 2020)
        #expect(detail.albumType == "EP")
        #expect(detail.genres == ["Pop", "Rock"])
        #expect(detail.description == " Notes ")
        #expect(detail.trackCount == 2)
        #expect(detail.durationMs == 2000)
        // No album cover: the first track's, as the original file.
        #expect(detail.artwork?.hash == cover)
        #expect(detail.artwork?.url.lastPathComponent.hasPrefix(cover) == true)
        #expect(try f.store.albumDetail("missing").value == nil)
    }

    @Test func albumTrackNumbersAreTheRecordedCatalogPositions() async throws {
        let f = try Fixture()
        let t1 = try await f.track("1", artist: "Zed", album: "Beta")
        let t2 = try await f.track("2", artist: "Zed", album: "Beta")
        let albumID: String = try #require(try f.column("SELECT album_id FROM track WHERE id = ?", [t1]))
        #expect(try f.store.albumTrackNumbers(albumID).value.isEmpty)

        try await f.store.pool.write { db in
            try db.execute(sql: "INSERT INTO album_track_number (album_id, track_id, number) VALUES (?, ?, 4)", arguments: [albumID, t1])
        }
        // A song the catalog lookup did not match has no number.
        #expect(try f.store.albumTrackNumbers(albumID).value == [t1: 4])
        #expect(try f.store.albumTrackNumbers(albumID).value[t2] == nil)
    }

    @Test func artistWithoutCoverNamesTheTrackCoverItsPlaceholderUses() async throws {
        let f = try Fixture()
        let a = try await f.track("1", artist: "Amy", album: "X")
        let b = try await f.track("2", artist: "Amy", album: "Y")
        let artistID: String = try #require(try f.column("SELECT id FROM artist WHERE display_name = 'Amy'"))
        let coverA = try f.store.storeArtwork(data: ResourceCommandTests.png(width: 4, height: 4, seed: 1), ext: "png")
        let coverB = try f.store.storeArtwork(data: ResourceCommandTests.png(width: 4, height: 4, seed: 2), ext: "png")
        try await f.store.setArtwork(.track(a), hash: coverA, source: .embedded(at: 1))
        try await f.store.setArtwork(.track(b), hash: coverB, source: .embedded(at: 1))
        try await f.store.setArtistMetadata([artistID], [
            "region": .text("UK"), "foreignName": .text("エイミー"), .genreTags: .textList(["Folk"]),
        ], source: .user(at: 2))

        // v1 takes the first track by ID that has a cover.
        let first = min(a, b) == a ? coverA : coverB
        let detail = try #require(try f.store.artistDetail(artistID).value)
        #expect(detail.artwork == nil)
        #expect(detail.placeholderArtwork?.hash == first)
        #expect(detail.trackCount == 2)
        #expect(detail.albumCount == 2)
        #expect(detail.region == "UK")
        #expect(detail.foreignName == "エイミー")
        #expect(detail.genres == ["Folk"])
        #expect(try f.store.artists(sortedBy: .name, ascending: true).value.first?.placeholderArtwork?.hash == first)

        let own = try f.store.storeArtwork(data: ResourceCommandTests.png(width: 4, height: 4, seed: 3), ext: "png")
        try await f.store.setArtwork(.artist(artistID), hash: own, source: .user(at: 3))
        let withCover = try #require(try f.store.artistDetail(artistID).value)
        #expect(withCover.artwork?.hash == own)
        #expect(withCover.placeholderArtwork == nil)
        #expect(try f.store.artists(sortedBy: .name, ascending: true).value.first?.placeholderArtwork == nil)
    }
}
