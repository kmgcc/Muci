import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// Plays, likes and playlists between the library and a server.
@Suite struct ServerSyncTests {
    private func library(_ songs: Int = 4, servers: [String] = ["NAS"]) async throws -> LibraryStore {
        let store = try LibraryStore.create(at: unusedLibraryURL(), name: "L", mode: "referenced")
        for server in servers {
            try await store.saveServer(ServerRecord(id: server, pluginID: "p", displayName: "Home", account: "me", routes: [URL(string: "http://nas.local")!]))
            let list = (1...songs).map { ServerSong(id: "\($0)", title: "Song \($0)", artists: ["A"], milliseconds: 60_000) }
            _ = try await store.putServerSongs(list, server: server)
            try await store.finishServerCatalog(server, listed: Set(list.map(\.id)))
        }
        return store
    }

    private func track(_ store: LibraryStore, _ item: String, _ server: String = "NAS") throws -> String {
        try #require(try store.pool.read { db in
            try String.fetchOne(db, sql: """
                SELECT t.id FROM track t JOIN media_location ml ON ml.media_asset_id = t.media_asset_id WHERE ml.server_id = ? AND ml.remote_item_id = ?
                """, arguments: [server, item])
        })
    }

    private func file(_ store: LibraryStore, _ id: String) async throws {
        try await store.pool.write { db in
            try db.execute(sql: "INSERT INTO media_asset (id, kind, original_file_name, byte_size) VALUES (?1, 'file', ?1, 1)", arguments: [id])
            try db.execute(sql: "INSERT INTO media_location (id, media_asset_id, kind, is_primary, availability) VALUES (?1, ?1, 'referenced', 1, 'available')", arguments: [id])
            try db.execute(sql: """
                INSERT INTO track (id, media_asset_id, title, artist_display, album_title, title_sort, duration_ms, availability, added_at, updated_seq, search_seq)
                VALUES (?1, ?1, ?1, '', '', x'00', 60000, 'available', 0, 1, 1)
                """, arguments: [id])
        }
    }

    private func like(_ store: LibraryStore, _ track: String) throws -> LikeState { try store.trackStats([track])[track]?.like ?? .none }

    private func items(_ store: LibraryStore, _ playlist: String) throws -> [String] {
        try store.linkedPlaylists("NAS").first { $0.id == playlist }?.items ?? []
    }

    // MARK: Plays

    @Test func aPlayIsQueuedOnceWhenTheSongWasHeard() async throws {
        let store = try await library(servers: ["NAS", "Attic"])
        let one = try track(store, "1"), other = try track(store, "1", "Attic")
        func play(_ ms: Int64, of length: Int64 = 60_000, _ outcome: String = "skipped", id: String = UUID().uuidString) async throws {
            try await store.recordPlaybackEvent(PlaybackEventInput(trackID: one, playedAt: 1000, playedMs: ms, durationMs: length, outcome: outcome, eventUUID: id))
        }
        try await play(29_000)
        try await play(1_000, PlaybackEventInput.tooShort)
        try await play(239_000, of: 600_000)
        #expect(try store.pendingPlays("NAS").isEmpty && !store.hasServerChanges("NAS"))
        try await play(30_000, id: "E")
        try await play(30_000, id: "E")
        #expect(try store.pendingPlays("NAS").map(\.itemID) == ["1"] && store.pendingPlays("Attic").isEmpty)
        // One recording on two servers: each hears of it.
        try await store.linkRecording([one, other])
        try await play(240_000, of: 600_000)
        #expect(try store.pendingPlays("NAS").count == 2 && store.pendingPlays("Attic").count == 1)

        let sequence = try store.changeSeq(), first = try #require(try store.pendingPlays("NAS").first)
        try await store.markPlaySent(first.id, true)
        #expect(try store.pendingPlays("NAS").first?.wasSent == true)
        try await store.removePendingPlay(first.id)
        #expect(try store.pendingPlays("NAS").count == 1)
        #expect(try store.changeSeq() == sequence, "notes for the server are no change of the library")
    }

    // MARK: Likes

    @Test func likesOfBothSidesComeTogetherAndThenFollowEachOther() async throws {
        let store = try await library()
        let (one, two, three) = (try track(store, "1"), try track(store, "2"), try track(store, "3"))
        try await store.pool.write { try $0.execute(sql: "INSERT INTO track_stats (track_id, like_state) VALUES (?, 'liked')", arguments: [one]) }
        try await store.setLike([three], .disliked)
        #expect(try store.pendingLikes("NAS").isEmpty, "a dislike is no news for the server")
        #expect(try await store.putServerLikes(["2", "3", "unknown"], server: "NAS", listIsFresh: false) == false)
        #expect(try like(store, one) == .liked && like(store, two) == .liked && like(store, three) == .disliked)
        #expect(try store.pendingLikes("NAS") == [PendingLike(itemID: "1", liked: true)])
        try await store.likeSent(PendingLike(itemID: "1", liked: true), server: "NAS")
        #expect(try !store.hasServerChanges("NAS"))

        // Taken away there: only once the songs themselves were listed again.
        #expect(try await store.putServerLikes(["1", "3"], server: "NAS", listIsFresh: false) == true)
        #expect(try like(store, two) == .liked)
        #expect(try await store.putServerLikes(["1", "3"], server: "NAS", listIsFresh: true) == false)
        #expect(try like(store, two) == .none && like(store, one) == .liked)
        #expect(try store.pendingLikes("NAS").isEmpty)

        // Changed here, and the server's old answer comes in after it.
        try await store.setLike([one], .none)
        #expect(try store.pendingLikes("NAS") == [PendingLike(itemID: "1", liked: false)])
        #expect(try await store.putServerLikes(["1", "3"], server: "NAS", listIsFresh: true) == false)
        #expect(try like(store, one) == .none && store.pendingLikes("NAS").count == 1)
        // Back again before it was sent: nothing to say.
        try await store.setLike([one], .liked)
        #expect(try store.pendingLikes("NAS").isEmpty)
    }

    @Test func aLikeKnowsWhenItWasGiven() async throws {
        let store = try await library(servers: ["NAS", "Attic"])
        let (one, two, other) = (try track(store, "1"), try track(store, "2"), try track(store, "1", "Attic"))
        func time(_ id: String) throws -> Int64? { try store.trackStats([id])[id]?.likeChangedAt }
        let start = LibraryStore.nowMs()
        _ = try await store.putServerLikes(["1", "2"], at: ["1": 1000], server: "NAS", listIsFresh: true)
        #expect(try time(one) == 1000, "the server knows")
        #expect(try #require(try time(two)) >= start)
        // Another song of the recording takes the like over as it is.
        try await store.linkRecording([one, other])
        #expect(try like(store, other) == .liked && time(other) == 1000)
        // Plays and a reset that leaves likes alone do not touch it.
        try await store.updateStats([one]) { _, stats in stats.playCount += 1 }
        try await store.setLike([one], .liked)
        try await store.resetStats([one])
        #expect(try time(one) == 1000)
        try await store.setLike([one], .none)
        #expect(try #require(try time(one)) >= start && time(other) == time(one))
    }

    @Test func aPlayKeepsTheServersSongItWasHeardFrom() async throws {
        let store = try await library()
        let one = try track(store, "1")
        var event = PlaybackEventInput(trackID: one, playedAt: 1000, playedMs: 60_000, durationMs: 60_000, outcome: "completed")
        event.details.remote = RemoteItem(serverID: "NAS", itemID: "1")
        try await store.recordPlaybackEvent(event)
        try await store.removeServer("NAS")
        let kept = try #require(try store.playbackHistory().first)
        #expect(kept.trackID == nil && kept.details.remote == RemoteItem(serverID: "NAS", itemID: "1"))
    }

    // MARK: Songs under a new ID

    @Test func aSongWhoseNameWasCorrectedOnTheServerStaysTheSame() async throws {
        let store = try await library(2)
        _ = try await store.putServerSongs([ServerSong(id: "old", title: "晴天 - Mia", milliseconds: 200_000, bytes: 5)], server: "NAS")
        try await store.finishServerCatalog("NAS", listed: ["1", "2", "old"])
        let id = try track(store, "old")
        try await store.setLike([id], .liked)
        let playlist = try await store.createPlaylist(name: "P", trackIDs: [id])
        try await store.recordPlaybackEvent(PlaybackEventInput(trackID: id, playedAt: 1000, playedMs: 150_000, durationMs: 200_000, outcome: "completed"))

        _ = try await store.putServerSongs([ServerSong(id: "new", title: "晴天", artists: ["Mia", "Noah"], album: "Sky", milliseconds: 200_900, bytes: 6)], server: "NAS")
        try await store.finishServerCatalog("NAS", listed: ["1", "2", "new"])
        #expect(try track(store, "new") == id)
        let row = try #require(try store.trackRows([id]).first)
        #expect(row.title == "晴天" && row.artist == "Mia、Noah" && row.album == "Sky" && row.durationMs == 200_900 && row.available)
        #expect(try store.librarySummary().value.tracks == 3)
        #expect(try await store.pool.read { try String.fetchAll($0, sql: "SELECT track_id FROM playlist_entry WHERE playlist_id = ?", arguments: [playlist]) } == [id])
        #expect(try await store.pool.read { try String.fetchAll($0, sql: "SELECT credited_name FROM track_artist WHERE track_id = ? ORDER BY position", arguments: [id]) } == ["Mia", "Noah"])
        // What the server had not heard yet goes to the song it has now.
        #expect(try like(store, id) == .liked && store.pendingLikes("NAS").map(\.itemID) == ["new"])
        #expect(try store.pendingPlays("NAS").map(\.itemID) == ["new"])
        // Nothing is left of the old file, and the next reading changes nothing.
        #expect(try await store.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM media_asset") } == 3)
        let sequence = try store.changeSeq()
        _ = try await store.putServerSongs([ServerSong(id: "new", title: "晴天", artists: ["Mia", "Noah"], album: "Sky", milliseconds: 200_900, bytes: 6)], server: "NAS")
        #expect(try store.changeSeq() == sequence)
    }

    private func renamed(_ id: String, _ title: String, _ artist: String?, _ ms: Int64 = 200_000) -> RenamedSong? {
        RenamedSong(id: id, asset: id, item: id, milliseconds: ms, title: title, artist: artist)
    }

    @Test(arguments: [
        ("Blue Sky", "A", "blue sky！", "A", true),
        ("Blue Sky - Mia", nil, "Blue Sky", "Mia", true),
        ("Mia - Blue Sky", "[Unknown Artist]", "Blue Sky", "Mia", true),
        ("Blue Sky", "Mia", "Blue Sky", "Noah", false),
        ("Blue Sky", "Mia", "Blue Sky (Live)", "Mia", false),
        ("Blue Sky", "Mia", "Blue", "Mia", false),
        ("Blue Sky - Mia", nil, "Blue Sky", "Noah", false),
    ])
    func onlyNearlyTheSameNameIsTheSameSong(_ old: String, _ oldArtist: String?, _ new: String, _ newArtist: String?, _ isSame: Bool) throws {
        let (a, b) = (try #require(renamed("a", old, oldArtist)), try #require(renamed("b", new, newArtist)))
        #expect(a.isRenamed(b) == isSame && b.isRenamed(a) == isSame)
    }

    @Test func aSongWithTwoCandidatesIsNotGuessed() throws {
        let old = try #require(renamed("old", "One", "A")), new = try #require(renamed("new", "One", "A", 201_999)), far = try #require(renamed("far", "One", "A", 202_001))
        #expect(RenamedSong.pairs([old], [new, far]).map { $0.1.id } == ["new"])
        #expect(RenamedSong.pairs([old], [new, try #require(renamed("other", "One", "A"))]).isEmpty)
        #expect(RenamedSong.pairs([old, try #require(renamed("second", "One", "A"))], [new]).isEmpty)
        #expect(renamed("x", "？！", "A") == nil && renamed("x", "One", "A", 0) == nil)
    }

    @Test func aSongThatLeftTheServerStaysLiked() async throws {
        let store = try await library()
        let one = try track(store, "1")
        _ = try await store.putServerLikes(["1"], server: "NAS", listIsFresh: true)
        try await store.finishServerCatalog("NAS", listed: ["2", "3", "4"])
        _ = try await store.putServerLikes([], server: "NAS", listIsFresh: true)
        #expect(try like(store, one) == .liked)
    }

    @Test func aRecordingHasOneLike() async throws {
        let store = try await library(servers: ["NAS", "Attic"])
        try await file(store, "file")
        let one = try track(store, "1"), other = try track(store, "1", "Attic")
        _ = try await store.putServerLikes(["1"], server: "NAS", listIsFresh: true)
        try await store.linkRecording(["file", one, other])
        #expect(try like(store, "file") == .liked && like(store, other) == .liked)
        #expect(try store.pendingLikes("NAS").isEmpty && store.pendingLikes("Attic") == [PendingLike(itemID: "1", liked: true)])
        try await store.setLike(["file"], .none)
        #expect(try store.pendingLikes("NAS") == [PendingLike(itemID: "1", liked: false)])
        #expect(try store.pendingLikes("Attic") == [PendingLike(itemID: "1", liked: false)])
    }

    // MARK: Playlists

    @Test func aServersPlaylistComesInAndFollows() async throws {
        let store = try await library()
        try await store.putServerPlaylist(ServerPlaylist(id: "r", name: "Road", comment: "c", revision: "1", items: ["2", "1", "x", "2"]), server: "NAS")
        let id = try #require(try store.linkedPlaylists("NAS").first?.id)
        #expect(try items(store, id) == ["2", "1", "2"] && store.playlistDetail(id).value?.server == PlaylistServer(id: "NAS", name: "Home", isEditable: true))
        #expect(try !store.hasServerChanges("NAS"))
        let sequence = try store.changeSeq()
        try await store.putServerPlaylist(ServerPlaylist(id: "r", name: "Road", comment: "c", revision: "1"), server: "NAS")
        #expect(try store.changeSeq() == sequence)

        // A song the library lacked arrives; the list itself is not read again.
        _ = try await store.putServerSongs([ServerSong(id: "x", title: "X")], server: "NAS")
        try await store.putServerPlaylist(ServerPlaylist(id: "r", name: "Trip", comment: "", revision: "1"), server: "NAS")
        #expect(try items(store, id) == ["2", "1", "x", "2"] && store.playlistDetail(id).value?.name == "Trip")

        // Taken out of the library, it is not taken out of the playlist.
        _ = try await store.removeTracks([track(store, "x")])
        #expect(try !store.hasServerChanges("NAS"))
        _ = try await store.removeFromPlaylist(id, trackIDs: [track(store, "1")])
        let list = try #require(try store.linkedPlaylists("NAS").first)
        #expect(list.edits > 0 && list.merged(with: ["2", "1", "x", "2"]) == ["2", "x", "2"])

        try await store.finishServerPlaylists("NAS", listed: [])
        #expect(try store.linkedPlaylists("NAS").isEmpty && store.playlistDetail(id).value?.server == nil, "changes the server never got are kept")
    }

    @Test func editsWaitAndMeetWhatChangedThere() async throws {
        let store = try await library()
        try await store.putServerPlaylist(ServerPlaylist(id: "r", name: "Road", items: ["1", "2"]), server: "NAS")
        let id = try #require(try store.linkedPlaylists("NAS").first?.id)
        try await file(store, "file")
        #expect(try await store.addTracks([track(store, "3"), "file"], toPlaylist: id) == AssignmentOutcome(changed: 1, elsewhere: 1))
        await #expect(throws: CommandError.self) { try await store.addToPlaylist(id, trackIDs: ["file"]) }
        try await store.updatePlaylist(id, name: "Mine")
        // An answer from before the edit changes neither.
        try await store.putServerPlaylist(ServerPlaylist(id: "r", name: "Road", items: ["1", "2", "4"]), server: "NAS")
        let list = try #require(try store.linkedPlaylists("NAS").first)
        #expect(list.name == "Mine" && list.hasNewName && list.items == ["1", "2", "3"])
        let result = list.merged(with: ["1", "2", "4"])
        #expect(result == ["1", "2", "4", "3"])

        // Edited once more while it was on its way.
        _ = try await store.removeFromPlaylist(id, trackIDs: [track(store, "1")])
        try await store.serverPlaylistRenamed(id, name: "Mine", comment: "")
        try await store.serverPlaylistSent(list, items: result, server: "NAS")
        let again = try #require(try store.linkedPlaylists("NAS").first)
        #expect(again.edits > 0 && !again.hasNewName && again.merged(with: result) == ["2", "4", "3"])
        try await store.serverPlaylistSent(again, items: ["2", "4", "3"], server: "NAS")
        #expect(try items(store, id) == ["2", "4", "3"] && !store.hasServerChanges("NAS"))
    }

    @Test func aPlaylistMadeHereForTheServer() async throws {
        let store = try await library()
        let one = try track(store, "1")
        let id = try await store.createPlaylist(name: "New", trackIDs: [one], server: "NAS")
        let list = try #require(try store.linkedPlaylists("NAS").first)
        #expect(list.remoteID == nil && list.items == ["1"])
        #expect(try store.hasServerChanges("NAS"))
        try await store.serverPlaylistCreated(id, remoteID: "n", name: "New", comment: "")
        try await store.serverPlaylistSent(list, items: ["1"], server: "NAS")
        #expect(try !store.hasServerChanges("NAS"))
        try await store.deletePlaylist(id)
        #expect(try store.deletedServerPlaylists("NAS") == ["n"])
        // Still in the server's list until it is told.
        try await store.putServerPlaylist(ServerPlaylist(id: "n", name: "New", items: ["1"]), server: "NAS")
        #expect(try store.linkedPlaylists("NAS").isEmpty)
        try await store.serverPlaylistDeleted("n", server: "NAS")
        #expect(try !store.hasServerChanges("NAS"))
    }

    @Test func aReadOnlyPlaylistIsOnlyShown() async throws {
        let store = try await library()
        try await store.putServerPlaylist(ServerPlaylist(id: "r", name: "Theirs", isEditable: false, items: ["1"]), server: "NAS")
        let id = try #require(try store.linkedPlaylists("NAS").first?.id), two = try track(store, "2")
        await #expect(throws: CommandError.self) { try await store.addTracks([two], toPlaylist: id) }
        await #expect(throws: CommandError.self) { try await store.updatePlaylist(id, name: "Mine") }
        await #expect(throws: CommandError.self) { try await store.deletePlaylist(id) }
        try await store.removeServer("NAS")
        #expect(try store.playlistRecords().value.isEmpty)
    }

    @Test(arguments: [
        (["1", "2"], ["1", "2"], ["2", "1", "3"], ["2", "1", "3"]),
        (["1", "2"], ["2", "1"], ["1", "2"], ["2", "1"]),
        (["1", "2", "3"], ["3", "2", "1"], ["1", "3", "4"], ["3", "4", "1"]),
        // Both added the same song.
        (["1"], ["1", "5"], ["1", "5"], ["1", "5"]),
        (["1", "2", "1"], ["1", "2", "1", "3"], ["1", "2"], ["1", "2", "3"]),
        ([], ["1"], ["x", "y"], ["x", "y", "1"]),
    ])
    func bothSidesOfAPlaylistMeet(_ agreed: [String], _ here: [String], _ there: [String], _ result: [String]) {
        #expect(PlaylistMerge.merge(agreed: agreed, here: here, there: there) == result)
    }
}
