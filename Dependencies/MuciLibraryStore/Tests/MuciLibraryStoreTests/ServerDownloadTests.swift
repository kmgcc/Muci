import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// Files of servers' songs that the library keeps, and songs a server dropped.
@Suite struct ServerDownloadTests {
    private func song(_ id: String, bytes: Int64 = 9) -> ServerSong {
        ServerSong(id: id, title: "Song \(id)", artists: ["A"], milliseconds: 60_000, audio: ImportedAudio(format: "flac"), bytes: bytes)
    }

    private func library(_ songs: Int = 4) async throws -> LibraryStore {
        let store = try LibraryStore.create(at: unusedLibraryURL(), name: "L", mode: "referenced")
        try await store.saveServer(ServerRecord(id: "NAS", pluginID: "p", displayName: "Home", account: "me", routes: [URL(string: "http://nas.local")!]))
        _ = try await store.putServerSongs((1...songs).map { song("\($0)") }, server: "NAS")
        try await store.finishServerCatalog("NAS", listed: Set((1...songs).map(String.init)))
        return store
    }

    private func track(_ store: LibraryStore, _ item: String) throws -> String? {
        try store.pool.read { db in
            try String.fetchOne(db, sql: "SELECT t.id FROM track t JOIN media_location ml ON ml.media_asset_id = t.media_asset_id WHERE ml.remote_item_id = ?", arguments: [item])
        }
    }

    private func songs(_ store: LibraryStore) throws -> [ServerDownload] { try store.serverDownloads().value.songs }
    private func isPlayable(_ store: LibraryStore, _ item: String) throws -> Bool {
        try store.playbackSnapshots([track(store, item)!]).value.first?.availability == "available"
    }

    @Test func aServerSongHasNoFileToAnalyse() async throws {
        let store = try await library(1), one = try #require(try track(store, "1"))
        #expect(try store.analysisTarget(trackID: one)?.isRemote == true)
        let unread = try store.audioPropertiesBacklog(limit: 10)
        #expect(unread.items.isEmpty && unread.remaining == 0)
    }

    @Test func aSongIsAskedForArrivesAndIsLetGo() async throws {
        let store = try await library(), one = try #require(try track(store, "1")), two = try #require(try track(store, "2"))
        try await store.requestDownloads([two, one, two])
        #expect(try songs(store).map(\.itemID) == ["2", "1"])
        #expect(try songs(store).allSatisfy(\.isWaiting))
        #expect(try await store.downloadArrived("2", server: "NAS", fileName: "two.flac", listedBytes: 9))
        #expect(try songs(store).first?.isWaiting == false)
        #expect(try store.serverOverviews().value.first?.downloaded == 1)
        #expect(try store.folderTracks(.server("NAS", part: .downloaded)).value.map(\.id) == [two])

        try await store.downloadFailed("1", server: "NAS", problem: "notFound")
        #expect(try songs(store).last?.isWaiting == false)
        try await store.requestDownloads([one])
        #expect(try songs(store).last?.isWaiting == true)

        try await store.removeDownloads([one, two])
        #expect(try songs(store).isEmpty)
        #expect(try await store.downloadArrived("1", server: "NAS", fileName: "one.flac", listedBytes: 9) == false, "let go of meanwhile")
        try await store.followDownloads(liked: true)
        #expect(try await store.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM server_download") } == 0)
    }

    @Test func anotherFileOnTheServerIsFetchedAgain() async throws {
        let store = try await library(), one = try #require(try track(store, "1"))
        try await store.requestDownloads([one])
        _ = try await store.downloadArrived("1", server: "NAS", fileName: "one.flac", listedBytes: 9)
        _ = try await store.putServerSongs([song("1", bytes: 12)], server: "NAS")
        let song = try #require(try songs(store).first)
        #expect(song.isWaiting && song.isOutdated && song.fileName == "one.flac")
        try await store.downloadsLost(["one.flac"])
        #expect(try songs(store).first?.fileName == nil)
    }

    @Test func likedSongsAndPlaylistsBringTheirSongs() async throws {
        let store = try await library()
        let (one, two, three) = (try #require(try track(store, "1")), try #require(try track(store, "2")), try #require(try track(store, "3")))
        try await store.setLike([one], .liked)
        try await store.followDownloads(liked: false)
        #expect(try songs(store).isEmpty)
        try await store.followDownloads(liked: true)
        #expect(try songs(store).map(\.itemID) == ["1"])

        let list = try await store.createPlaylist(name: "P", trackIDs: [two, one])
        try await store.setPlaylistDownloads(list, true, liked: true)
        _ = try await store.addTracks([three], toPlaylist: list)
        try await store.followDownloads(liked: true)
        #expect(try songs(store).map(\.itemID) == ["1", "2", "3"])
        #expect(try store.serverDownloads().value.playlists == [list])

        // Let go of by name, it stays away.
        try await store.removeDownloads([three])
        try await store.followDownloads(liked: true)
        #expect(try songs(store).map(\.itemID) == ["1", "2"])
        try await store.setPlaylistDownloads(list, true, liked: true)
        #expect(try songs(store).map(\.itemID) == ["1", "2", "3"])

        // The liked one stays when the playlist no longer asks.
        try await store.setPlaylistDownloads(list, false, liked: true)
        #expect(try songs(store).map(\.itemID) == ["1"])
        // Taking the like back keeps the file.
        try await store.setLike([one], .none)
        try await store.followDownloads(liked: true)
        #expect(try songs(store).map(\.itemID) == ["1"])
    }

    @Test func aDroppedSongPlaysWhileItsFileIsHere() async throws {
        let store = try await library(), one = try #require(try track(store, "1"))
        try await store.requestDownloads([one])
        _ = try await store.downloadArrived("1", server: "NAS", fileName: "one.flac", listedBytes: 9)
        try await store.finishServerCatalog("NAS", listed: ["3", "4"])
        #expect(try isPlayable(store, "1"))
        #expect(try !isPlayable(store, "2"))
        #expect(try store.serverOverviews().value.first?.gone == 2)
        #expect(try store.folderTracks(.server("NAS", part: .gone)).value.count == 2)
        #expect(try store.serverSongs(among: [one]).isEmpty)

        try await store.removeDownloads([one])
        #expect(try !isPlayable(store, "1"))
        try await store.removeGoneServerSongs("NAS", among: [one])
        #expect(try track(store, "1") == nil)
        #expect(try track(store, "2") != nil)
        try await store.removeGoneServerSongs("NAS")
        #expect(try track(store, "2") == nil)
        #expect(try store.librarySummary().value.tracks == 2)
        // Back on the server, it is a song like any other.
        _ = try await store.putServerSongs([song("1")], server: "NAS")
        #expect(try track(store, "1") != nil)
    }

    @Test func droppedSongsLeaveWithTheNextListWhenAskedTo() async throws {
        let store = try await library(60)
        let without1 = Set((2...60).map(String.init)), without2 = Set((3...60).map(String.init))
        #expect(try store.lacksServerSongs("NAS", listed: without1, removesGone: false))
        try await store.finishServerCatalog("NAS", listed: without1, removesGone: true)
        #expect(try track(store, "1") != nil && !isPlayable(store, "1"))
        // Marked already, it is looked for again only before it is removed.
        #expect(try !store.lacksServerSongs("NAS", listed: without1, removesGone: false))
        #expect(try store.lacksServerSongs("NAS", listed: without1, removesGone: true))
        // Each song waits for a list of its own.
        try await store.finishServerCatalog("NAS", listed: without2, removesGone: true)
        #expect(try track(store, "1") == nil && track(store, "2") != nil)
        // Back in time, it stays.
        _ = try await store.putServerSongs([song("2")], server: "NAS")
        try await store.finishServerCatalog("NAS", listed: without1, removesGone: true)
        #expect(try isPlayable(store, "2"))
        // Most of the list missing is no reason to delete it.
        for _ in 0..<2 { try await store.finishServerCatalog("NAS", listed: ["2", "3"], removesGone: true) }
        #expect(try store.librarySummary().value.tracks == 59)
        try await store.finishServerCatalog("NAS", listed: [], removesGone: true)
        #expect(try store.librarySummary().value.tracks == 59)
    }

    @Test func aSongWithoutATitleSaysSo() async throws {
        let store = try await library()
        var one = song("8"), two = song("9")
        (one.title, two.title) = ("", "  ")
        _ = try await store.putServerSongs([one, two], server: "NAS")
        let ids = try [#require(try track(store, "8")), #require(try track(store, "9"))]
        #expect(try store.trackRows(ids).map(\.title) == ["未知歌曲", "未知歌曲"])
        // Two of them are not one recording for that.
        #expect(try await store.linkSongsAlike() == 0)
        one.title = "Named"
        _ = try await store.putServerSongs([one], server: "NAS")
        #expect(try store.trackRows([ids[0]]).first?.title == "Named")
    }
}
