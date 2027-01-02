import AVFoundation
import GRDB
@testable import MuciLibraryStore
import MusicSources
import PluginKit
import SwiftUI
import XCTest
@testable import kmgccc_player
@testable import MuciBackgroundWork
@testable import MuciLibraryPages
@testable import MuciModels
@testable import MuciPlayer
@testable import MuciTheme

/// Three songs and one account's likes, plays and playlists.
private nonisolated final class Shelf: @unchecked Sendable {
    private let lock = NSLock()
    private var isOnline = true
    private var likes: Set<String> = ["2"], plays: [String] = [], lists: [String: (name: String, songs: [String])] = ["r": ("Road", ["1", "2", "1"])]
    private var songs = ["1", "2", "3"], audio = Data()
    /// Songs and playlists the server turns down.
    private var refused: Set<String> = []
    /// Songs on a page of the list, and whether the second page gets lost.
    private var pageSize = 500, losesSecondPage = false
    /// Songs removed from the server as soon as it has sent a first page.
    private var leaving: Set<String> = []
    /// Bumped with every change, as a server's time stamp would be.
    private var stamp = 0

    var state: (likes: Set<String>, plays: [String], lists: [String: (name: String, songs: [String])]) { lock.withLock { (likes: likes, plays: plays, lists: lists) } }
    func change(_ body: (inout Set<String>, inout [String: (name: String, songs: [String])]) -> Void) {
        lock.withLock { body(&likes, &lists); stamp += 1 }
    }
    func setSongs(_ ids: [String], audio data: Data? = nil) { lock.withLock { songs = ids; audio = data ?? audio } }
    func setOnline(_ on: Bool) { lock.withLock { isOnline = on } }
    func dropAfterNextPage(_ ids: Set<String>) { lock.withLock { leaving = ids } }
    func refuse(_ ids: Set<String>) { lock.withLock { refused = ids } }
    func setPages(of size: Int, losingSecond: Bool) { lock.withLock { pageSize = size; losesSecondPage = losingSecond } }

    func answer(_ request: TestServer.Request) -> TestServer.Reply {
        let parts = URLComponents(string: request.path), method = parts?.path.split(separator: "/").last.map(String.init) ?? ""
        func all(_ name: String) -> [String] { parts?.queryItems?.filter { $0.name == name }.compactMap(\.value) ?? [] }
        func one(_ name: String) -> String { all(name).first ?? "" }
        func song(_ id: String) -> String { #"{"id":"\#(id)","title":"Song \#(id)","artist":"A","album":"Record","duration":60,"suffix":"flac","size":9}"# }
        func list(_ id: String) -> String {
            let list = lists[id]!
            return #"{"id":"\#(id)","name":"\#(list.name)","owner":"me","songCount":\#(list.songs.count),"changed":"\#(stamp)","entry":[\#(list.songs.map(song).joined(separator: ","))]}"#
        }
        return lock.withLock {
            guard isOnline else { return .text(503, "text/plain", "away") }
            if ["star", "unstar", "getPlaylist", "createPlaylist"].contains(method), refused.contains(one("id")) || refused.contains(one("name")) {
                return .text(200, "application/json", #"{"subsonic-response":{"status":"failed","version":"1.16.1","type":"test","error":{"code":0,"message":"no"}}}"#)
            }
            var body = ""
            switch method {
            case "search3":
                let offset = Int(one("songOffset")) ?? 0
                if offset > 0, losesSecondPage { return .text(503, "text/plain", "away") }
                body = #""searchResult3":{"song":[\#(songs.dropFirst(offset).prefix(pageSize).map(song).joined(separator: ","))]}"#
                songs.removeAll(where: leaving.contains)
                leaving = []
            case "stream": return songs.contains(one("id")) && !audio.isEmpty ? .file(audio) : .text(404, "text/plain", "")
            case "getStarred2": body = #""starred2":{"song":[\#(likes.sorted().map(song).joined(separator: ","))]}"#
            case "star": likes.insert(one("id"))
            case "unstar": likes.remove(one("id"))
            case "scrobble": plays.append(one("id"))
            case "getPlaylists": body = #""playlists":{"playlist":[\#(lists.keys.sorted().map(list).joined(separator: ","))]}"#
            case "getPlaylist": body = #""playlist":\#(list(one("id")))"#
            case "createPlaylist":
                stamp += 1
                let id = !one("playlistId").isEmpty ? one("playlistId") : lists["new"] == nil ? "new" : "new\(stamp)"
                lists[id] = (lists[id]?.name ?? one("name"), all("songId"))
                body = #""playlist":\#(list(id))"#
            case "updatePlaylist":
                stamp += 1
                if !one("name").isEmpty { lists[one("playlistId")]?.name = one("name") }
                lists[one("playlistId")]?.songs += all("songIdToAdd")
            case "deletePlaylist": lists[one("id")] = nil
            default: break
            }
            return .text(200, "application/json", #"{"subsonic-response":{"status":"ok","version":"1.16.1","type":"test"\#(body.isEmpty ? "" : "," + body)}}"#)
        }
    }
}

private nonisolated struct Plugin: MuciPlugin {
    var descriptor: PluginDescriptor
    func capabilities(using host: any PluginHost) -> PluginCapabilities { PluginCapabilities() }
}

/// design §9.5, §10.5, §12.3: the app's side of importing into a library
/// and deleting from it, on real audio files.
@MainActor
final class StoreImportTests: XCTestCase {
    private var root: URL!
    private var music: URL!
    private var session: StoreLibrarySession!
    private let uiState = UIStateViewModel()
    private let scheduler = BackgroundWorkScheduler(conditions: SystemConditionMonitor())

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("store-import-\(UUID().uuidString)").resolvingSymlinksInPath()
        music = root.appendingPathComponent("Music", isDirectory: true)
        try FileManager.default.createDirectory(at: music, withIntermediateDirectories: true)
        scheduler.start()
    }

    override func tearDown() async throws {
        if let session, let store = session.store, let info = try? store.libraryInfo() {
            await session.close()
            // The index of this library lives outside it.
            try? FileManager.default.removeItem(at: LibraryDerivedData.root(libraryID: info.id, instanceID: info.instanceID).deletingLastPathComponent())
        }
        session = nil
        try? FileManager.default.removeItem(at: root)
    }

    private func open(mode: String, at parent: URL? = nil, offersServers: Bool = true) async throws -> LibraryStore {
        let library = (parent ?? root).appendingPathComponent("Library", isDirectory: true)
        let created = try LibraryStore.create(at: library, name: "L", mode: mode)
        let id = try XCTUnwrap(UUID(uuidString: try created.libraryInfo().id))
        try created.close()
        session = StoreLibrarySession(context: LibraryContext(
            id: id, rootURL: library, generation: 1))
        try await session.open(registry: LibraryRegistryV2())
        await session.load()
        session.attach(uiState: uiState, scheduler: scheduler, loudnessEnabled: false, looksUpOnline: false, offersServers: offersServers)
        return try XCTUnwrap(session.store)
    }

    /// One song, for whoever asks.
    private func subsonicServer() async throws -> TestServer {
        try await TestServer { request, _ in
            func answer(_ body: String) -> TestServer.Reply {
                .text(200, "application/json", #"{"subsonic-response":{"status":"ok","version":"1.16.1","type":"test"\#(body)}}"#)
            }
            guard request.path.contains("search3") else { return answer("") }
            let song = #"{"id":"1","title":"One","artist":"A","album":"Record","duration":60,"suffix":"flac","size":9}"#
            return answer(#","searchResult3":{"song":[\#(request.path.contains("songOffset=0") ? song : "")]}"#)
        }
    }

    private func record(_ account: String, _ routes: [URL]) -> ServerRecord {
        ServerRecord(id: UUID().uuidString, pluginID: "opensubsonic", displayName: "", account: account, routes: routes)
    }

    private func settled(_ service: StoreServerService, _ ids: [String]) async throws {
        for _ in 0..<500 where ids.contains(where: { service.states[$0]?.isBusy == true }) { try await Task.sleep(for: .milliseconds(10)) }
    }

    func testAServersSongsJoinTheLibraryAndLeaveWithIt() async throws {
        let store = try await open(mode: "referenced")
        let server = try await subsonicServer()
        let passwords = ServerPasswords(service: "kmgccc.player.tests.\(UUID().uuidString)")
        let sources = try XCTUnwrap(session.playback?.playbackService.remoteSources)
        let service = StoreServerService(session: session, sources: sources, passwords: passwords, plugins: MusicPlugins())
        let dead = try XCTUnwrap(URL(string: "http://127.0.0.1:1")), live = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)"))

        do {
            try await service.add(service.verify(record("me", [dead]), password: "p"))
            XCTFail("a server that does not answer was added")
        } catch { XCTAssertEqual(ServerProblem(error), .unreachable) }
        XCTAssertTrue(try store.servers().isEmpty)

        try await service.add(service.verify(record("me", [dead, live]), password: "p"))
        let id = try XCTUnwrap(store.servers().first?.id)
        for _ in 0..<500 where service.states[id]?.isBusy == true { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(service.states[id]?.problem)
        let overview = try XCTUnwrap(store.serverOverviews().value.first)
        XCTAssertEqual(overview.server.displayName, "test")
        XCTAssertEqual(overview.songs, 1)
        XCTAssertNotNil(overview.indexedAt)
        XCTAssertEqual(service.status(of: .browse, on: id)?.summary, "可用")
        XCTAssertEqual(service.status(of: .editMetadata, on: id)?.summary, "当前版本尚未提供")
        XCTAssertEqual(try passwords.read(id), "p")

        // The player gets it as a song of that server.
        let ids = try store.trackIDs(matching: .all([]), orderedBy: [TrackOrdering(.addedAt)]).value
        let tracks = try await XCTUnwrap(session.playback).tracks(ids, session: session)
        XCTAssertEqual(tracks.first?.mediaLocator, .remote(RemoteTrackID(source: SourceInstanceID(id), item: "1")))
        XCTAssertNil(session.deletedSongFiles { _ in ids })

        try await service.remove(id)
        XCTAssertTrue(try store.servers().isEmpty)
        XCTAssertEqual(try store.librarySummary().value.tracks, 0)
        XCTAssertNil(sources[SourceInstanceID(id)])
        XCTAssertThrowsError(try passwords.read(id))
        await service.stop()
    }

    private func eventually(_ what: String, line: UInt = #line, _ condition: () throws -> Bool) async throws {
        for _ in 0..<1000 {
            if try condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("never happened: \(what)", line: line)
    }

    func testPlaysLikesAndPlaylistsGoBothWays() async throws {
        let store = try await open(mode: "undecided"), shelf = Shelf()
        let server = try await TestServer { request, _ in shelf.answer(request) }
        let sources = try XCTUnwrap(session.playback?.playbackService.remoteSources)
        let passwords = ServerPasswords(service: "kmgccc.player.tests.\(UUID().uuidString)")
        let service = StoreServerService(session: session, sources: sources, passwords: passwords, plugins: MusicPlugins())
        await service.start()
        let live = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)"))
        try await service.add(service.verify(record("me", [live]), password: "p"))
        let id = try XCTUnwrap(store.servers().first?.id)
        try await eventually("the playlist comes in") { try store.linkedPlaylists(id).first?.items == ["1", "2", "1"] }
        func track(_ item: String) throws -> String {
            try XCTUnwrap(store.trackRows(try store.trackIDs(matching: .all([]), orderedBy: [TrackOrdering(.title)]).value).first { $0.title == "Song \(item)" }?.id)
        }
        let (one, two, three) = (try track("1"), try track("2"), try track("3"))
        XCTAssertEqual(try store.trackStats([two])[two]?.like, .liked)

        // Away: everything waits, and arrives once.
        shelf.setOnline(false)
        let road = try XCTUnwrap(store.linkedPlaylists(id).first?.id)
        try await store.setLike([one], .liked)
        try await store.setLike([two], .none)
        try await store.recordPlaybackEvent(PlaybackEventInput(trackID: three, playedAt: 1_000_000, playedMs: 60_000, durationMs: 60_000, outcome: "completed"))
        _ = try await store.addTracks([three], toPlaylist: road)
        try await store.updatePlaylist(road, name: "Trip")
        _ = try await store.createPlaylist(name: "Made here", trackIDs: [two], server: id)
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertTrue(try store.hasServerChanges(id))
        XCTAssertTrue(shelf.state.plays.isEmpty)
        // Meanwhile someone changes the same list there.
        shelf.change { _, lists in lists["r"]?.songs = ["1", "2"] }
        shelf.setOnline(true)
        service.refresh(id, readsSongs: false)
        try await eventually("the server hears of it") { try !store.hasServerChanges(id) }
        let state = shelf.state
        XCTAssertEqual(state.likes, ["1"])
        XCTAssertEqual(state.plays, ["3"])
        XCTAssertEqual(state.lists["r"]?.name, "Trip")
        XCTAssertEqual(state.lists["r"]?.songs, ["1", "2", "3"])
        XCTAssertEqual(state.lists["new"]?.songs, ["2"])
        XCTAssertEqual(try store.linkedPlaylists(id).count, 2)

        // Sent without being asked, a moment after the change.
        let made = try XCTUnwrap(store.linkedPlaylists(id).first { $0.remoteID == "new" }?.id)
        try await store.deletePlaylist(made)
        try await eventually("the deletion is sent") { shelf.state.lists["new"] == nil }

        // Gone there: the list of songs is read first, then it goes here.
        shelf.change { likes, lists in
            likes = ["3"]
            lists["r"] = nil
        }
        service.refresh(id, readsSongs: false)
        try await eventually("it follows") { try store.linkedPlaylists(id).isEmpty && store.trackStats([one])[one]?.like == LikeState.none }
        XCTAssertEqual(try store.trackStats([three])[three]?.like, .liked)
        XCTAssertEqual(shelf.state.plays, ["3"])
        await service.stop()
        try? await service.remove(id)
    }

    /// The list breaks off after its first page, and the next connection, which
    /// nobody asked for the list, reads all of it.
    func testAListThatBrokeOffIsReadToItsEndLater() async throws {
        let store = try await open(mode: "undecided"), shelf = Shelf()
        shelf.setPages(of: 2, losingSecond: true)
        let server = try await TestServer { request, _ in shelf.answer(request) }
        let sources = try XCTUnwrap(session.playback?.playbackService.remoteSources)
        let service = StoreServerService(session: session, sources: sources, passwords: ServerPasswords(service: "kmgccc.player.tests.\(UUID().uuidString)"), plugins: MusicPlugins())
        let live = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)"))
        try await service.add(service.verify(record("me", [live]), password: "p"))
        let id = try XCTUnwrap(store.servers().first?.id)
        try await settled(service, [id])
        XCTAssertEqual(service.states[id]?.problem, .unreachable)
        XCTAssertEqual(try store.librarySummary().value.tracks, 2)

        // It breaks off again: still not done, and still said so.
        service.refresh(id, readsSongs: false)
        try await settled(service, [id])
        XCTAssertEqual(service.states[id]?.problem, .unreachable)

        shelf.setPages(of: 2, losingSecond: false)
        service.refresh(id, readsSongs: false, quietly: true)
        try await eventually("the rest comes in") { try store.librarySummary().value.tracks == 3 }
        try await settled(service, [id])
        XCTAssertNil(service.states[id]?.problem)
        XCTAssertNotNil(try store.serverOverviews().value.first?.indexedAt)

        // Read a moment ago, it is left alone.
        shelf.setSongs(["1", "2", "3", "4"])
        service.refresh(id, readsSongs: false)
        try await settled(service, [id])
        XCTAssertEqual(try store.librarySummary().value.tracks, 3)
        try? await service.remove(id)
        await service.stop()
    }

    /// An App that stays open hears of new songs without being asked.
    func testAnOldListIsReadAgainWithTheNextConnection() async throws {
        let store = try await open(mode: "undecided"), shelf = Shelf()
        let server = try await TestServer { request, _ in shelf.answer(request) }
        let sources = try XCTUnwrap(session.playback?.playbackService.remoteSources)
        let service = StoreServerService(session: session, sources: sources, passwords: ServerPasswords(service: "kmgccc.player.tests.\(UUID().uuidString)"), plugins: MusicPlugins(), songsLast: .zero)
        let live = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)"))
        try await service.add(service.verify(record("me", [live]), password: "p"))
        let id = try XCTUnwrap(store.servers().first?.id)
        try await settled(service, [id])
        XCTAssertEqual(try store.librarySummary().value.tracks, 3)
        shelf.setSongs(["1", "2", "3", "4"])
        service.refresh(id, readsSongs: false)
        try await eventually("the new song comes in") { try store.librarySummary().value.tracks == 4 }
        try? await service.remove(id)
        await service.stop()
    }

    /// A song removed while the list is read moves the others up a place: one
    /// of them is on no page, yet still on the server.
    func testAListThatChangesWhileItIsReadLosesNoSong() async throws {
        let store = try await open(mode: "undecided"), shelf = Shelf()
        shelf.setSongs(["1", "2", "3", "4", "5", "6"])
        shelf.setPages(of: 2, losingSecond: false)
        let server = try await TestServer { request, _ in shelf.answer(request) }
        let sources = try XCTUnwrap(session.playback?.playbackService.remoteSources)
        let service = StoreServerService(session: session, sources: sources, passwords: ServerPasswords(service: "kmgccc.player.tests.\(UUID().uuidString)"), plugins: MusicPlugins())
        let live = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)"))
        try await service.add(service.verify(record("me", [live]), password: "p"))
        let id = try XCTUnwrap(store.servers().first?.id)
        func here() throws -> [Int?] { let item = try store.serverOverviews().value.first; return [item?.songs, item?.gone] }
        func read() async throws {
            try await settled(service, [id])
            service.refresh(id, readsSongs: true)
            try await settled(service, [id])
            XCTAssertNil(service.states[id]?.problem)
        }
        try await settled(service, [id])
        XCTAssertEqual(try here(), [6, 0])

        // "3" is on no page of the first reading.
        shelf.dropAfterNextPage(["1"])
        try await read()
        XCTAssertEqual(try here(), [6, 0])
        try await read()
        XCTAssertEqual(try here(), [5, 1], "only the one removed there")

        // To be removed here as well, a song has to be missing from two lists.
        try await store.finishServerCatalog(id, listed: ["3", "4", "5", "6"], removesGone: true)
        XCTAssertEqual(try here(), [4, 1])
        XCTAssertEqual(try store.librarySummary().value.tracks, 5)

        _ = try await store.putServerSongs([ServerSong(id: "7", title: "", artists: ["A"], milliseconds: 1, audio: ImportedAudio(format: "flac"))], server: id)
        XCTAssertTrue(try store.trackRows(store.trackIDs(matching: .all([]), orderedBy: [TrackOrdering(.title)]).value).contains { $0.title == "未知歌曲" })
        try? await service.remove(id)
        await service.stop()
    }

    /// What the server turns down waits; everything else is exchanged.
    func testOneRefusedSongOrPlaylistLeavesTheOthersToGoOn() async throws {
        let store = try await open(mode: "undecided"), shelf = Shelf()
        shelf.change { _, lists in lists["s"] = ("Sea", ["3"]) }
        // "1" and "r" come first in their lists.
        shelf.refuse(["1", "r", "Refused"])
        let server = try await TestServer { request, _ in shelf.answer(request) }
        let sources = try XCTUnwrap(session.playback?.playbackService.remoteSources)
        let service = StoreServerService(session: session, sources: sources, passwords: ServerPasswords(service: "kmgccc.player.tests.\(UUID().uuidString)"), plugins: MusicPlugins())
        await service.start()
        let live = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)"))
        try await service.add(service.verify(record("me", [live]), password: "p"))
        let id = try XCTUnwrap(store.servers().first?.id)
        try await eventually("the other playlist comes in") { try store.linkedPlaylists(id).map(\.remoteID) == ["s"] }
        func track(_ item: String) throws -> String {
            try XCTUnwrap(store.trackRows(try store.trackIDs(matching: .all([]), orderedBy: [TrackOrdering(.title)]).value).first { $0.title == "Song \(item)" }?.id)
        }
        let (one, two, three) = (try track("1"), try track("2"), try track("3"))

        try await store.setLike([one, three], .liked)
        // The server has it a moment before the library notes that.
        try await eventually("the other like is sent") { try shelf.state.likes == ["2", "3"] && store.pendingLikes(id).map(\.itemID) == ["1"] }

        _ = try await store.createPlaylist(name: "Refused", trackIDs: [two], server: id)
        _ = try await store.createPlaylist(name: "Taken", trackIDs: [two], server: id)
        try await eventually("the other playlist is made") { shelf.state.lists["new"]?.name == "Taken" }

        // What changed there is read although a like has to wait.
        shelf.change { likes, _ in likes.remove("2") }
        service.refresh(id, readsSongs: true)
        try await eventually("the change there arrives") { try store.trackStats([two])[two]?.like == LikeState.none }
        XCTAssertEqual(try store.pendingLikes(id).map(\.itemID), ["1"])

        // Taken after all, what waited arrives.
        try await settled(service, [id])
        shelf.refuse([])
        service.refresh(id, readsSongs: false)
        try await eventually("the like arrives") { shelf.state.likes == ["1", "3"] }
        try await eventually("the playlists arrive") {
            try store.linkedPlaylists(id).contains { $0.remoteID == "r" } && shelf.state.lists.values.contains { $0.name == "Refused" }
        }
        try? await service.remove(id)
        await service.stop()
    }

    func testLikedAndChosenSongsAreDownloadedAndOutliveTheServersCopy() async throws {
        let store = try await open(mode: "undecided"), shelf = Shelf()
        let audio = TestSong(seconds: 1).wav
        shelf.setSongs(["1", "2", "3"], audio: audio)
        let server = try await TestServer { request, _ in shelf.answer(request) }
        let playback = try XCTUnwrap(session.playback), sources = playback.playbackService.remoteSources
        let downloads = try XCTUnwrap(session.downloads)
        let service = StoreServerService(session: session, sources: sources, passwords: ServerPasswords(service: "kmgccc.player.tests.\(UUID().uuidString)"), plugins: MusicPlugins())
        await service.start()
        let live = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)"))
        try await service.add(service.verify(record("me", [live]), password: "p"))
        let id = try XCTUnwrap(store.servers().first?.id)
        func list() throws -> [ServerDownload] { try store.serverDownloads().value.songs }
        // The server says that "2" is liked.
        try await eventually("the liked song arrives") { try list().first?.fileName != nil }
        XCTAssertEqual(try list().map(\.itemID), ["2"])
        let file = store.downloadsURL.appendingPathComponent(try XCTUnwrap(list().first?.fileName))
        XCTAssertEqual(file.lastPathComponent, "A - Song 2.flac")
        XCTAssertEqual(try Data(contentsOf: file), audio)
        XCTAssertEqual(try store.downloadsURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        // It came by itself, so nobody is told.
        XCTAssertNotEqual(uiState.sidebarNotice?.tag, .finishedDownloads)

        // A playlist brings its songs, one of them already here.
        let road = try XCTUnwrap(store.linkedPlaylists(id).first?.id)
        let items = try store.serverSongItems()
        XCTAssertEqual(Set(items.map(\.itemID)), ["1", "2", "3"])
        try await downloads.follow(playlist: road, true, songs: items.filter { $0.itemID == "1" }.map(\.trackID))
        try await eventually("the playlist arrives") { try list().count { $0.fileName != nil } == 2 }
        try await eventually("it is said") { self.uiState.sidebarNotice?.message == "已下载“Song 1”" }

        // Gone there, both still play here, also without the server.
        shelf.setSongs(["3"])
        service.refresh(id, readsSongs: true)
        try await eventually("they are gone") { try store.serverOverviews().value.first?.gone == 2 }
        shelf.setOnline(false)
        sources.setAnswering(false, SourceInstanceID(id))
        let two = try XCTUnwrap(list().first { $0.itemID == "2" })
        let tracks = try await playback.tracks([two.trackID], session: session)
        let track = try XCTUnwrap(tracks.first)
        XCTAssertTrue(track.availability.isPlayable)
        guard case .remote(let song) = track.mediaLocator else { return XCTFail("not a server's song") }
        let resource = try await RemoteAudioOpener.open(song, from: sources, trackID: track.id)
        XCTAssertEqual(resource.file.remote?.fileURL.lastPathComponent, file.lastPathComponent)
        resource.lease.release()

        // Cleared, the file goes with the song.
        try await store.removeGoneServerSongs(id)
        try await eventually("the files go") { !FileManager.default.fileExists(atPath: file.path) }
        XCTAssertEqual(try store.librarySummary().value.tracks, 1)
        shelf.setOnline(true)
        await service.stop()
        try? await service.remove(id)
    }

    /// A library of a server alone: no folder, no stored audio, and the choice
    /// between the two waits for the first local song.
    func testALibraryStartsInTheCloudAndTakesLocalSongsLater() async throws {
        let store = try await open(mode: "undecided")
        let server = try await subsonicServer()
        let passwords = ServerPasswords(service: "kmgccc.player.tests.\(UUID().uuidString)")
        let sources = try XCTUnwrap(session.playback?.playbackService.remoteSources)
        let service = StoreServerService(session: session, sources: sources, passwords: passwords, plugins: MusicPlugins())
        let live = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)"))
        let pending = try await service.verify(record("me", [live]), password: "p")
        XCTAssertTrue(try store.servers().isEmpty, "signing in keeps nothing")
        XCTAssertThrowsError(try passwords.read(pending.id))
        try await service.add(pending)
        try await settled(service, [pending.id])

        XCTAssertEqual(session.mode, .undecided)
        XCTAssertFalse(session.capabilities.followsFolders || session.capabilities.storesAudio)
        XCTAssertTrue(try store.sources().value.isEmpty)
        let media = session.context.rootURL.appendingPathComponent("Media").path
        XCTAssertFalse(FileManager.default.fileExists(atPath: media))
        let importer = try XCTUnwrap(session.importer)
        do {
            _ = try await importer.importUnattended([music], playlistID: nil, placement: .inPlace, looksUp: false)
            XCTFail("local songs came in before the choice")
        } catch { XCTAssertEqual(error as? StoreLibrarySessionError, .modeUndecided) }

        try await session.chooseMode(.managed)
        XCTAssertEqual(session.mode, .managed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: media))
        do {
            try await session.chooseMode(.referenced)
            XCTFail("the choice was made twice")
        } catch {}
        XCTAssertEqual(session.mode, .managed)
        XCTAssertEqual(try store.librarySummary().value.tracks, 1)
        try await service.remove(pending.id)
        await service.stop()
    }

    func testTwoAccountsStayApartAndRestWithTheirPlugin() async throws {
        let store = try await open(mode: "referenced")
        let server = try await subsonicServer()
        let suite = "kmgccc.player.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let plugins = MusicPlugins(defaults: defaults), passwords = ServerPasswords(service: suite)
        let sources = try XCTUnwrap(session.playback?.playbackService.remoteSources)
        let service = StoreServerService(session: session, sources: sources, passwords: passwords, plugins: plugins)
        let live = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)"))
        let one = try await service.verify(record("one", [live]), password: "1"), two = try await service.verify(record("two", [live]), password: "2")
        for pending in [one, two] { try await service.add(pending) }
        try await settled(service, [one.id, two.id])

        var renamed = one.record
        renamed.displayName = "Home"
        try await service.change(renamed, password: nil)
        try await settled(service, [one.id])
        let names = Dictionary(uniqueKeysWithValues: try store.servers().map { ($0.account, $0.displayName) })
        XCTAssertEqual(names, ["one": "Home", "two": "test"])
        XCTAssertEqual(try passwords.read(one.id) + passwords.read(two.id), "12")

        plugins.setEnabled(false, for: "opensubsonic")
        await service.pluginChanged("opensubsonic")
        XCTAssertEqual(service.states[one.id]?.problem, .pluginOff)
        XCTAssertNil(sources[SourceInstanceID(two.id)])
        XCTAssertEqual(try store.libraryCounts().value.tracks, 2, "their songs stay")
        XCTAssertEqual(try store.librarySummary().value.tracks, 1, "one song that both accounts have")
        do {
            _ = try await service.verify(record("three", [live]), password: "3")
            XCTFail("a plugin that is off was used")
        } catch { XCTAssertEqual(ServerProblem(error), .pluginOff) }

        plugins.setEnabled(true, for: "opensubsonic")
        await service.pluginChanged("opensubsonic")
        try await settled(service, [one.id, two.id])
        XCTAssertNil(service.states[one.id]?.problem)
        XCTAssertNotNil(sources[SourceInstanceID(two.id)])
        for id in [one.id, two.id] { try await service.remove(id) }
        await service.stop()
    }

    func testWithoutServersALibraryOnlyHasItsFolders() async throws {
        _ = try await open(mode: "managed", offersServers: false)
        XCTAssertNil(session.servers)
        XCTAssertNil(session.downloads)
        XCTAssertFalse(session.hasMusicSources)
        XCTAssertNotNil(session.sync)
        XCTAssertNotNil(session.work)
    }

    /// Behind the proxy of the music server first, then at its own port.
    func testMuciSyncIsLookedForBesideTheMusicServer() {
        func places(_ route: String) -> [String] { StoreDeviceSyncService.addresses(beside: URL(string: route)!).map(\.absoluteString) }
        XCTAssertEqual(places("https://music.example.com"),
                       ["https://music.example.com/muci-sync", "https://music.example.com:4534", "http://music.example.com:4534"])
        XCTAssertEqual(places("https://music.example.com:8443/navidrome").first, "https://music.example.com:8443/muci-sync")
        XCTAssertEqual(places("http://192.168.1.2:4533"), ["http://192.168.1.2:4534"])
    }

    /// The test host is the App as it is released.
    func testTheReleasedAppOffersNoServers() {
        XCTAssertFalse(MusicServers.areOffered)
        XCTAssertEqual(MusicPlugins.shared.sourceTypes, [.localFiles])
        XCTAssertFalse(SettingsCategory.plugins.isOffered)
        let anchors = Set(SettingsSearchIndex.entries.map(\.anchor))
        XCTAssertTrue(anchors.contains("library.sources"))
        XCTAssertTrue(anchors.isDisjoint(with: ["plugins.installed", "library.serverSongs"]))
    }

    func testKindsOfSourcesFollowTheInstalledPlugins() throws {
        let suite = "kmgccc.player.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let installed = [
            Plugin(descriptor: PluginDescriptor(id: "cloud", name: "Cloud", version: "1", source: SourceDescription(place: .cloud, symbol: "cloud", summary: ""))),
            Plugin(descriptor: PluginDescriptor(id: "disc", name: "Disc", version: "1", source: SourceDescription(place: .local, symbol: "opticaldisc", summary: ""))),
            Plugin(descriptor: PluginDescriptor(id: "words", name: "Lyrics", version: "1")),
        ]
        let plugins = MusicPlugins(installed: installed, defaults: defaults)
        XCTAssertEqual(plugins.sourceTypes.map(\.id), [MusicSourceType.localFiles.id, "cloud", "disc"])

        plugins.setEnabled(false, for: "cloud")
        XCTAssertEqual(plugins.sourceTypes.map(\.id), [MusicSourceType.localFiles.id, "disc"])
        XCTAssertNil(plugins.enabled("cloud"))
        XCTAssertFalse(MusicPlugins(installed: installed, defaults: defaults).isEnabled("cloud"))
        XCTAssertTrue(MusicPlugins(defaults: defaults).sourceTypes.contains { $0.id == "opensubsonic" })
    }

    @discardableResult
    private func audio(_ path: String, seconds: Double = 2, tone: Float = 0.1, settings: [String: Any]? = nil) throws -> URL {
        let url = music.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let file = try AVAudioFile(forWriting: url, settings: settings ?? format.settings)
        let frames = AVAudioFrameCount(seconds * 44_100)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        for i in 0..<Int(frames) { buffer.floatChannelData![0][i] = tone * sin(Float(i) * 0.05) }
        try file.write(from: buffer)
        return url
    }

    private func sheet(_ path: String, for audio: String) throws -> URL {
        let url = music.appendingPathComponent(path)
        try """
            PERFORMER "Band"
            TITLE "Record"
            FILE "\(audio)" WAVE
              TRACK 01 AUDIO
                TITLE "One"
                INDEX 01 00:00:00
              TRACK 02 AUDIO
                TITLE "Two"
                INDEX 01 00:01:00
            """.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func strings(_ sql: String) throws -> [String] {
        try XCTUnwrap(session.store).pool.read { try String.fetchAll($0, sql: sql) }
    }

    private func importFiles(_ urls: [URL], to target: StoreImportService.Target = .init()) async throws -> ImportSummary {
        let summary = await session.importer?.importFiles(urls, to: target, origin: .menu)
        return try XCTUnwrap(summary)
    }

    func testInPlaceImportRecordsSourcesAndPlays() async throws {
        let store = try await open(mode: "referenced")
        try audio("Album/Artist - Song.wav")
        let single = try audio("Elsewhere/Loose.wav", tone: 0.2)
        let playlist = try await store.createPlaylist(name: "P")
        let summary = try await importFiles([music.appendingPathComponent("Album"), single], to: .init(playlistID: playlist))
        XCTAssertEqual(summary.newTracks, 2)
        XCTAssertEqual(summary.failed, 0, "\(summary.failures)")
        // No tags: the file name fills title and artist.
        XCTAssertEqual(try strings("SELECT artist_display || '/' || title FROM track ORDER BY title"), ["/Loose", "Artist/Song"])
        XCTAssertEqual(try strings("SELECT kind || ':' || display_name FROM source ORDER BY kind"), ["directory:Album", "file:Loose.wav"])
        XCTAssertEqual(try strings("SELECT relative_path FROM media_location ORDER BY relative_path"), ["Artist - Song.wav", "Loose.wav"])
        XCTAssertEqual(try strings("SELECT s.display_name FROM playlist_source_binding b JOIN source s ON s.id = b.source_id"), ["Album"])
        XCTAssertEqual(try store.playlistDetail(playlist).value?.trackCount, 2)

        // Both play through their source, right after the import.
        let playback = try XCTUnwrap(session.playback)
        let tracks = try await playback.tracks(try strings("SELECT id FROM track"), session: session)
        let resolver = LocalAudioResourceResolver(paths: MuciPlayer.LibraryPaths(rootURL: session.context.rootURL),
                                                  authorizedSourceRoots: playback.sourceRoots.snapshot())
        for track in tracks { XCTAssertNoThrow(try resolver.resolve(track.mediaLocator)) }

        // The same again adds nothing; the outer folder takes the inner source in.
        let again = try await importFiles([music.appendingPathComponent("Album"), single])
        XCTAssertEqual(again.newTracks, 0)
        XCTAssertEqual(again.duplicates, 2)
        _ = try await importFiles([music])
        XCTAssertEqual(try strings("SELECT display_name FROM source WHERE kind = 'directory'"), ["Music"])
        XCTAssertEqual(try strings("SELECT count(*) FROM track"), ["2"])
    }

    /// A folder source that takes what is imported.
    private func folder(_ placement: ImportFilePlacement) async throws -> URL {
        let url = music.appendingPathComponent("Songs", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try audio("Songs/first.wav", tone: 0.3)
        let summary = await session.importer?.importFiles([url], to: .init(), origin: .setup)
        XCTAssertNotNil(summary)
        try await session.setImportPlacement(placement)
        return url
    }

    func testChosenFolderIsMovedWithItsStructure() async throws {
        _ = try await open(mode: "referenced")
        let songs = try await folder(.move)
        try audio("Drop/CD1/a.wav")
        try Data("[00:00.00]words".utf8).write(to: music.appendingPathComponent("Drop/CD1/a.lrc"))
        let summary = try await importFiles([music.appendingPathComponent("Drop")])
        XCTAssertEqual(summary.newTracks, 1, "\(summary.failures)")
        XCTAssertEqual(try strings("SELECT display_name FROM source"), ["Songs"])
        XCTAssertEqual(try strings("SELECT relative_path FROM media_location ORDER BY relative_path"), ["Drop/CD1/a.wav", "first.wav"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: songs.appendingPathComponent("Drop/CD1/a.lrc").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: music.appendingPathComponent("Drop").path))
        XCTAssertEqual(try strings("SELECT id FROM pending_file_operation"), [])
    }

    /// A client that adds a source gets the source, whatever imports do; a
    /// job keeps the placement it was asked with.
    func testJobsKeepThePlacementTheyWereAskedWith() async throws {
        _ = try await open(mode: "referenced")
        let songs = try await folder(.copy)
        try audio("Second/b.wav")
        let loose = try audio("Elsewhere/loose.wav", tone: 0.4)
        for (url, placement) in [(music.appendingPathComponent("Second"), ImportFilePlacement.inPlace), (loose, .copy)] {
            let job = try XCTUnwrap(session.startImportJob(LibraryInitialImportSelection(urls: [url]), playlistID: nil, placement: placement, policy: .migration))
            if placement == .copy { try await session.setImportPlacement(.inPlace) }
            for _ in 0..<500 where session.operations.taskDescriptor(operationID: job.id)?.finishedAt == nil { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(session.operations.taskDescriptor(operationID: job.id)?.retrySpec?.filePlacement, placement.rawValue)
        }
        XCTAssertEqual(try strings("SELECT display_name FROM source ORDER BY display_name"), ["Second", "Songs"])
        XCTAssertEqual(try strings("SELECT relative_path FROM media_location ORDER BY relative_path"), ["b.wav", "first.wav", "loose.wav"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: songs.appendingPathComponent("loose.wav").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: songs.appendingPathComponent("Second").path))
    }

    func testShownPreferencesFollowChangesMadeElsewhere() async throws {
        try await open(mode: "referenced")
        let shown = LiveQueryModel<StoreFilePreferences>()
        shown.start(session: session, dependency: StoreFilePreferences.dependency) { try StoreFilePreferences.read($0) }
        defer { shown.stop() }
        func settles(on expected: StoreFilePreferences, line: UInt = #line) async throws {
            for _ in 0..<250 where shown.value != expected { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(shown.value, expected, line: line)
        }
        try await settles(on: StoreFilePreferences())
        _ = try await folder(.copy)
        let source = try await session.importFolder()?.id
        XCTAssertNotNil(source)
        try await settles(on: StoreFilePreferences(importPlacement: .copy, importFolderID: source))
        try await session.setDeletePolicy(.recycleSource)
        try await settles(on: StoreFilePreferences(importPlacement: .copy, importFolderID: source, deletePolicy: .recycleSource))
    }

    func testSheetIsCopiedWithItsAudio() async throws {
        _ = try await open(mode: "referenced")
        let songs = try await folder(.copy)
        try audio("Loose/disc.wav")
        let cue = try sheet("Loose/disc.cue", for: "disc.wav")
        let summary = try await importFiles([cue])
        XCTAssertEqual(summary.newTracks, 2, "\(summary.failures)")
        XCTAssertEqual(try strings("SELECT relative_path FROM media_location WHERE relative_path LIKE '%disc%'"), ["disc/disc.wav"])
        XCTAssertEqual(try strings("SELECT relative_path FROM media_companion"), ["disc/disc.cue"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: songs.appendingPathComponent("disc/disc.cue").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cue.path))
        XCTAssertEqual(try strings("SELECT id FROM pending_file_operation"), [])
    }

    func testSongOutsideTheFoldersMovesInOnRequest() async throws {
        let store = try await open(mode: "referenced")
        let loose = try audio("Elsewhere/loose.wav")
        _ = try await importFiles([loose])
        let track = try XCTUnwrap(strings("SELECT id FROM track").first)
        let songs = try await folder(.inPlace)
        XCTAssertTrue(try store.hasFilingSubjects(tracks: [track]))
        await session.importer?.moveToFolder([try XCTUnwrap(UUID(uuidString: track))])
        XCTAssertEqual(try strings("SELECT ml.relative_path FROM media_location ml JOIN track t ON t.media_asset_id = ml.media_asset_id WHERE t.id = '\(track)'"),
                       ["loose.wav"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: songs.appendingPathComponent("loose.wav").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: loose.path))
        XCTAssertFalse(try store.hasFilingSubjects(tracks: [track]))
    }

    func testPageNamesTheSongs() async throws {
        _ = try await open(mode: "managed")
        let url = try audio("x.wav")
        _ = try await importFiles([url], to: .init(override: .init(artist: "Zed")))
        XCTAssertEqual(try strings("SELECT artist_display FROM track"), ["Zed"])
        XCTAssertEqual(try strings("SELECT origin FROM metadata_value WHERE field = 'artist'"), ["user"])
    }

    func testManagedCopyLeavesWithItsSong() async throws {
        _ = try await open(mode: "managed")
        let original = try audio("a.wav")
        _ = try await importFiles([original])
        let path = try XCTUnwrap(strings("SELECT managed_path FROM media_location").first)
        let copy = session.context.rootURL.appendingPathComponent("Media/" + path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
        XCTAssertEqual(try strings("SELECT count(*) FROM source"), ["0"])
        let id = try XCTUnwrap(strings("SELECT id FROM track").first.flatMap(UUID.init(uuidString:)))
        await StoreLibraryWrites(session: session, uiState: uiState).deleteTracks([id])
        XCTAssertEqual(try strings("SELECT count(*) FROM track"), ["0"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))
    }

    func testDeletingInPlaceKeepsTheFileAndScansPassItOver() async throws {
        let store = try await open(mode: "referenced")
        let file = try audio("a.wav")
        _ = try await importFiles([music])
        let id = try XCTUnwrap(strings("SELECT id FROM track").first.flatMap(UUID.init(uuidString:)))
        await StoreLibraryWrites(session: session, uiState: uiState).deleteTracks([id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        let source = try XCTUnwrap(store.sources().value.first)
        try audio("b.wav", tone: 0.3)
        await session.sync?.scan(source.id)
        XCTAssertEqual(try strings("SELECT title FROM track"), ["b"])
        await session.sync?.scan(source.id)
        XCTAssertEqual(uiState.sidebarNotice?.message, "没有新歌曲，已跳过 1 首移除过的歌曲")
        // Choosing it again is a wish to have it.
        _ = try await importFiles([file])
        XCTAssertEqual(try strings("SELECT title FROM track ORDER BY title"), ["a", "b"])
    }

    func testKnownFileIsSplitOnlyAfterApproval() async throws {
        let store = try await open(mode: "referenced")
        try audio("disc.wav")
        _ = try await importFiles([music])
        let whole = try XCTUnwrap(strings("SELECT id FROM track").first)
        _ = try await store.setLike([whole], .liked)
        let cue = try sheet("disc.cue", for: "disc.wav")
        let source = try XCTUnwrap(store.sources().value.first)
        // A scan offers the split of a sheet that came later, and so does
        // choosing the sheet; the song stays whole until then.
        await session.sync?.scan(source.id)
        XCTAssertEqual(try strings("SELECT title FROM track"), ["disc"])
        XCTAssertEqual(uiState.pendingAudioExpansions.map(\.trackCount), [2])
        _ = try await importFiles([cue])
        XCTAssertEqual(uiState.pendingAudioExpansions.count, 1)
        let proposal = try XCTUnwrap(uiState.pendingAudioExpansions.first)
        XCTAssertEqual(proposal.trackCount, 2)
        XCTAssertEqual(proposal.oldTrackIDs.map(\.uuidString), [whole])

        let review = Task { await session.importer?.reviewSplits([proposal]) }
        while uiState.pendingAudioAreaChoice == nil { try await Task.sleep(for: .milliseconds(10)) }
        uiState.pendingAudioAreaChoice?.finish(0)
        await review.value
        XCTAssertEqual(try strings("SELECT title FROM track ORDER BY segment_index"), ["One", "Two"])
        XCTAssertEqual(try strings("SELECT DISTINCT artist_display || '/' || album_title FROM track"), ["Band/Record"])
        XCTAssertEqual(try strings("SELECT count(*) FROM media_asset"), ["1"])
        XCTAssertTrue(uiState.pendingAudioExpansions.isEmpty)
        await session.sync?.scan(source.id)
        XCTAssertTrue(uiState.pendingAudioExpansions.isEmpty)

        // One track removed stays out of scans, and comes back by hand.
        let two = try XCTUnwrap(strings("SELECT id FROM track WHERE title = 'Two'").first.flatMap(UUID.init(uuidString:)))
        await StoreLibraryWrites(session: session, uiState: uiState).deleteTracks([two])
        await session.sync?.scan(source.id)
        XCTAssertEqual(try strings("SELECT title FROM track"), ["One"])
        _ = try await importFiles([music.appendingPathComponent("disc.cue")])
        XCTAssertEqual(try strings("SELECT title FROM track ORDER BY segment_index"), ["One", "Two"])
    }

    /// No page shows the playlist: the queue follows it all the same.
    func testQueueFollowsItsPlaylistUntilItIsEdited() async throws {
        let store = try await open(mode: "referenced")
        for name in ["a", "b", "c", "d"] { try audio("\(name).wav", seconds: 20, tone: 0) }
        _ = try await importFiles([music])
        let ids = Dictionary(uniqueKeysWithValues: try strings("SELECT title || ' ' || id FROM track").map { ($0.prefix(1).description, String($0.dropFirst(2))) })
        let playlist = try await store.createPlaylist(name: "P")
        _ = try await store.addToPlaylist(playlist, trackIDs: ["a", "b", "c"].map { ids[$0]! })
        let playback = try XCTUnwrap(session.playback), player = playback.playerViewModel
        func queue() -> [String] { player.currentQueueTracks.map(\.title) }
        func expect(_ titles: [String], _ line: UInt = #line) async throws {
            for _ in 0..<120 where queue() != titles { try await Task.sleep(for: .milliseconds(25)) }
            XCTAssertEqual(queue(), titles, line: line)
        }
        func play(_ source: LibraryQueueSource, _ titles: [String]) async throws {
            player.playTracks(try await playback.tracks(titles.map { ids[$0]! }, session: session), startingAt: 1,
                              libraryQueueSource: source, startPolicy: .forceSequentialTemporary)
        }

        try await play(.playlistInOwnOrder(playlist), ["a", "b", "c"])
        _ = try await store.addToPlaylist(playlist, trackIDs: [ids["d"]!])
        try await expect(["a", "b", "c", "d"])
        _ = try await store.removeFromPlaylist(playlist, trackIDs: [ids["a"]!])
        try await expect(["b", "c", "d"])
        // The playing song leaves the list and plays on; the next one stays next.
        player.next()
        _ = try await store.removeFromPlaylist(playlist, trackIDs: [ids["c"]!])
        try await expect(["b", "c", "d"])
        XCTAssertEqual(player.currentTrack?.title, "c")
        XCTAssertEqual(player.nextQueuedTrack?.title, "d")
        XCTAssertEqual(player.playbackQueueSnapshot()?.followsSource, true)

        // Edited by hand, or only a part of the list: it keeps its songs.
        for edited in [true, false] {
            try await play(edited ? .playlistInOwnOrder(playlist) : .part(of: .playlist(playlist)), ["a", "b"])
            if edited { player.appendTracksToQueue(try await playback.tracks([ids["c"]!], session: session)) }
            let before = queue()
            _ = try await store.addToPlaylist(playlist, trackIDs: [ids[edited ? "a" : "c"]!])
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertEqual(queue(), before)
        }
        player.stop()
    }

    /// All Albums: a search left one album, which was deleted; clearing the
    /// search shows the others again.
    func testAlbumsComeBackAfterTheOnlyMatchWasDeleted() async throws {
        let store = try await open(mode: "referenced")
        for i in 0..<60 { try audio("song\(i).wav", seconds: 0.2) }
        _ = try await importFiles([music])
        try await store.pool.write { db in
            for (i, id) in try String.fetchAll(db, sql: "SELECT id FROM track").enumerated() {
                let album = UUID().uuidString
                try db.execute(sql: "INSERT INTO album (id, canonical_key, display_title) VALUES (?, ?, ?)", arguments: [album, album, "Record \(i) end"])
                try db.execute(sql: "UPDATE track SET album_id = ? WHERE id = ?", arguments: [album, id])
            }
        }
        let browse = try XCTUnwrap(session.browse), collections = try XCTUnwrap(session.collections)
        browse.select(.allAlbums)
        let host = NSHostingView(rootView: StoreCollectionListView(session: session, browse: browse, collections: collections, kind: .albums)
            .environment(uiState).environmentObject(ThemeStore.shared).environment(\.storeLibrarySession, session))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        func ink() async throws -> Int {
            for _ in 0..<16 { host.layoutSubtreeIfNeeded(); window.displayIfNeeded(); try await Task.sleep(for: .milliseconds(25)) }
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            var colors = Set<String>(), rows = 0
            for y in stride(from: 0, to: image.pixelsHigh, by: 4) {
                colors.removeAll()
                for x in stride(from: 0, to: image.pixelsWide, by: 4) { colors.insert(image.colorAt(x: x, y: y)?.description ?? "") }
                if colors.count > 2 { rows += 1 }
            }
            return rows
        }
        let full = try await ink()
        for offset in [CGFloat(0), 2_000] {
            func scroll(_ view: NSView) -> NSScrollView? { view as? NSScrollView ?? view.subviews.lazy.compactMap(scroll).first }
            let list = try XCTUnwrap(scroll(host))
            list.contentView.scroll(to: NSPoint(x: 0, y: offset)); list.reflectScrolledClipView(list.contentView)
            _ = try await ink()
            let name = offset == 0 ? "Record 41 end" : "Record 23 end"
            for end in 1...name.count { browse.searchText = String(name.prefix(end)); try await Task.sleep(for: .milliseconds(20)) }
            let one = try await ink()
            let album = try XCTUnwrap(collections.albums.value?.first { $0.title == name })
            await StoreLibraryWrites(session: session, uiState: uiState).deleteAlbum(album.id)
            let none = try await ink()
            browse.searchText = ""
            let back = try await ink()
            XCTAssertGreaterThan(back, full / 2)
        }
    }

    func testNCMIsConvertedOnceBesideTheOriginal() async throws {
        let store = try await open(mode: "referenced")
        let flac = try audio("plain.flac", settings: [
            AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1, AVEncoderBitDepthHintKey: 16
        ])
        let metadata = NCMMetadata(musicName: "Night", artist: [["Ann"], ["Bo"]], album: "Disc", albumPic: "", format: "flac",
                                   bitrate: 900_000, duration: 2_000)
        let ncm = music.appendingPathComponent("night.ncm")
        try SyntheticNCM.make(metadata: metadata, audio: Data(contentsOf: flac)).write(to: ncm)
        try FileManager.default.removeItem(at: flac)

        let summary = try await importFiles([music])
        XCTAssertEqual(summary.newTracks, 1, "\(summary.failures)")
        let output = music.appendingPathComponent("NCM 转换/Night.flac")
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
        XCTAssertEqual(try strings("SELECT title || '/' || album_title FROM track"), ["Night/Disc"])
        XCTAssertEqual(try strings("SELECT a.display_name FROM track_artist ta JOIN artist a ON a.id = ta.artist_id ORDER BY a.display_name"), ["Ann", "Bo"])
        XCTAssertEqual(try strings("SELECT relative_path || '|' || last_known_path FROM media_location"), ["night.ncm|\(try output.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath ?? "")"])
        XCTAssertEqual(try strings("SELECT count(*) FROM pending_file_operation"), ["0"])

        // The scan neither converts again nor takes the output for a song.
        let source = try XCTUnwrap(store.sources().value.first)
        await session.sync?.scan(source.id)
        XCTAssertEqual(try strings("SELECT count(*) FROM track"), ["1"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.deletingLastPathComponent().path)
            .filter { $0.hasSuffix(".flac") }, ["Night.flac"])
    }

    /// The original goes to the Trash, its song leaves the library, the
    /// converted file goes too; then the original is put back.
    func testAnNCMPutBackAfterItsSongWasRemovedReturns() async throws {
        _ = try await open(mode: "referenced")
        let flac = try audio("plain.flac", settings: [
            AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1, AVEncoderBitDepthHintKey: 16
        ])
        let metadata = NCMMetadata(musicName: "Night", artist: [["Ann"]], album: "Disc", albumPic: "", format: "flac", bitrate: 900_000, duration: 2_000)
        try SyntheticNCM.make(metadata: metadata, audio: Data(contentsOf: flac)).write(to: music.appendingPathComponent("night.ncm"))
        try FileManager.default.removeItem(at: flac)
        _ = try await importFiles([music])
        let id = try XCTUnwrap(strings("SELECT id FROM track").first.flatMap(UUID.init(uuidString:)))
        try await Task.sleep(for: .seconds(2))

        try shell("mkdir .Trash && mv Music/night.ncm .Trash/")
        await StoreLibraryWrites(session: session, uiState: uiState).deleteTracks([id])
        XCTAssertEqual(try strings("SELECT title FROM track"), [])
        try shell("mv 'Music/NCM 转换/Night.flac' .Trash/")
        try await Task.sleep(for: .seconds(3))
        try shell("mv .Trash/night.ncm Music/")
        for _ in 0..<200 where try strings("SELECT title FROM track").isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(try strings("SELECT title || '/' || availability FROM track"), ["Night/available"])
    }

    func testScanningTheLibraryLooksAtEverySourceAndSaysWhatItFound() async throws {
        _ = try await open(mode: "referenced")
        try audio("One/a.wav")
        try audio("Two/b.wav", tone: 0.2)
        _ = try await importFiles([music.appendingPathComponent("One"), music.appendingPathComponent("Two")])
        await session.sync?.scanAll()
        XCTAssertEqual(uiState.sidebarNotice?.message, "没有新歌曲")
        // Otherwise the folder watch may be first.
        try await session.sync?.setAutomatic(false)
        try audio("One/c.wav", tone: 0.3)
        try audio("Two/d.wav", tone: 0.4)
        await session.sync?.scanAll()
        XCTAssertEqual(uiState.sidebarNotice?.message, "新增 2 首歌曲")
        XCTAssertEqual(try strings("SELECT title FROM track ORDER BY title"), ["a", "b", "c", "d"])
    }

    private func shell(_ script: String) throws {
        // The app's own changes are left out of the disk's events.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        process.currentDirectoryURL = root
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, script)
    }

    private func waitForSource(_ status: String) async throws {
        for _ in 0..<150 where try strings("SELECT status FROM source") != [status] { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(try strings("SELECT status FROM source"), [status])
    }

    /// A folder put back where it was plays again by itself: told by the
    /// disk, or found when the listener returns to the app.
    func testAFolderPutBackIsAvailableAgain() async throws {
        _ = try await open(mode: "referenced")
        try audio("Album/Song.wav")
        try await importFiles([music.appendingPathComponent("Album")])
        try shell("mkdir .Trash")
        for followsDisk in [true, false] {
            try await session.sync?.setAutomatic(true)
            try shell("mv Music/Album .Trash/Album")
            try await waitForSource("offline")
            try await session.sync?.setAutomatic(followsDisk)
            try await Task.sleep(for: .seconds(2))
            try shell("mv .Trash/Album Music/Album")
            if !followsDisk { NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp) }
            try await waitForSource("available")
            XCTAssertNil(uiState.sidebarNotice)
        }
    }

    /// The notice stays, and the job says that the import stopped.
    /// Two sources on one disk, as most libraries have: nothing is refreshed
    /// by hand here.
    func testFilesAddedToAndRemovedFromTwoSourcesAreNoticed() async throws {
        _ = try await open(mode: "referenced")
        try audio("One/first.wav")
        try audio("Two/second.wav", tone: 0.2)
        try audio("Spare/third.wav", tone: 0.3)
        try audio("Spare/fourth.wav", tone: 0.4)
        for folder in ["One", "Two"] { _ = try await importFiles([music.appendingPathComponent(folder)]) }
        XCTAssertEqual(try strings("SELECT kind FROM source"), ["directory", "directory"])
        // The system has begun to report both folders.
        try await Task.sleep(for: .seconds(2))

        func wait(_ sql: String, _ expected: [String], _ line: UInt = #line) async throws {
            for _ in 0..<200 where try strings(sql) != expected { try await Task.sleep(for: .milliseconds(100)) }
            XCTAssertEqual(try strings(sql), expected, line: line)
        }
        try shell("cd Music && mv Spare/third.wav One/ && mv Spare/fourth.wav Two/")
        try await wait("SELECT title FROM track ORDER BY title", ["first", "fourth", "second", "third"])
        try shell("cd Music && rm One/first.wav Two/second.wav")
        try await wait("SELECT title FROM track WHERE availability = 'missing' ORDER BY title", ["first", "second"])
        // Looked at whole once, they go on from the disk's position.
        await session.sync?.scanAll()
        try await wait("SELECT CASE WHEN fsevents_last_event_id IS NULL THEN 'none' ELSE 'kept' END FROM source", ["kept", "kept"])
    }

    func testAFullDiskIsSaidUntilTheNextImport() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VOLUME_TESTS"] == "1", "VOLUME_TESTS=1 makes a disk image")
        let mount = root.appendingPathComponent("Small", isDirectory: true)
        try shell("hdiutil create -size 90m -fs APFS -volname MuciSmall small.dmg && mkdir Small && hdiutil attach small.dmg -nobrowse -mountpoint Small")
        addTeardownBlock { [root] in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            process.arguments = ["detach", "-force", mount.path]
            try process.run()
            process.waitUntilExit()
            try? FileManager.default.removeItem(at: root!)
        }
        for i in 0..<12 { try audio("Many/\(i).wav", seconds: 20, tone: 0.1 + Float(i) * 0.01) }
        _ = try await open(mode: "managed", at: mount)
        let summary = try await importFiles([music.appendingPathComponent("Many")])
        XCTAssertNotNil(summary.stoppedBy)
        XCTAssertLessThan(summary.newTracks, 12)
        try await Task.sleep(for: .seconds(9))
        XCTAssertEqual(uiState.sidebarNotice?.message, "磁盘空间不足，导入已停止")
        let job = try XCTUnwrap((session.operations.taskDescriptors + session.operations.recentTaskDescriptors).first { $0.kind == .importFiles })
        XCTAssertEqual(job.state, .partialFailure)
        XCTAssertEqual(job.completedCount, summary.imported + summary.duplicates)
        await session.close()
    }

    func testOtherPlayersFindTheirSongInTheLibrary() async throws {
        let store = try await open(mode: "managed")
        _ = try await importFiles([try audio("Amy - Dawn.wav"), try audio("Ben - Dusk.wav", tone: 0.2)])
        let id = try XCTUnwrap(strings("SELECT id FROM track WHERE title = 'Dawn'").first.flatMap(UUID.init(uuidString:)))
        let ttml = "<tt xmlns=\"http://www.w3.org/ns/ttml\"><body><div><p begin=\"00:00.000\" end=\"00:01.000\">Hello</p></div></body></tt>"
        try await store.setLyrics(id.uuidString, format: .ttml, text: ttml, source: .user(at: 1))
        let matching = StoreExternalMatching(store: store, libraryRoot: session.context.rootURL)
        let found = await matching.candidates(title: "Dawn", artist: "Amy")
        XCTAssertEqual(found.map(\.id), [id])
        let none = await matching.candidates(title: "Elsewhere", artist: "Amy")
        XCTAssertFalse(none.contains { $0.title == "Dawn" && $0.artist != "Amy" })
        let track = await matching.track(id), lyrics = await matching.lyricsTTML(of: id), artwork = await matching.artwork(of: id)
        XCTAssertEqual(track?.title, "Dawn")
        XCTAssertEqual(lyrics?.contains("Hello"), true)
        XCTAssertNil(artwork)
        // A cached match holds until the library changes; listening is no change.
        let before = await matching.revision()
        try await store.updateStats([id.uuidString]) { _, stats in stats.playCount += 1 }
        let played = await matching.revision()
        XCTAssertEqual(played, before)
        try await store.setTrackMetadata([id.uuidString], ["title": .text("Morning")], source: .user(at: 2))
        let renamed = await matching.revision()
        XCTAssertNotEqual(renamed, before)
    }

    func testBrokenFileFailsAloneAndLeavesNoSource() async throws {
        _ = try await open(mode: "referenced")
        let good = try audio("good.wav")
        let bad = music.appendingPathComponent("bad.wav")
        try Data("not audio".utf8).write(to: bad)
        let summary = try await importFiles([good, bad])
        XCTAssertEqual(summary.newTracks, 1)
        XCTAssertEqual(summary.failures.map(\.url.lastPathComponent), ["bad.wav"])
        XCTAssertEqual(try strings("SELECT display_name FROM source"), ["good.wav"])
        XCTAssertEqual(uiState.libraryImportFailureReports.count, 1)
    }

    func testRemovingASourceKeepsItsFiles() async throws {
        let store = try await open(mode: "referenced")
        let file = try audio("a.wav")
        _ = try await importFiles([music])
        let source = try XCTUnwrap(store.sources().value.first)
        await session.importer?.removeSource(source.id)
        XCTAssertEqual(try strings("SELECT count(*) FROM track"), ["0"])
        XCTAssertNil(session.sourceURL(source.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    /// The import ends with its source instead of holding the removal up,
    /// and leaves neither songs nor messages about its files.
    func testRemovingASourceEndsItsImport() async throws {
        _ = try await open(mode: "referenced")
        for index in 0..<40 { try audio("Many/\(index).wav", tone: 0.1 + Float(index) * 0.01) }
        try Data("not audio".utf8).write(to: music.appendingPathComponent("Many/bad.wav"))
        let importer = try XCTUnwrap(session.importer)
        let folder = music.appendingPathComponent("Many")
        let importing = Task { await importer.importFiles([folder], to: .init(), origin: .menu) }
        for _ in 0..<500 where try strings("SELECT id FROM source").isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let source = try XCTUnwrap(strings("SELECT id FROM source").first)
        await importer.removeSource(source)
        _ = await importing.value
        XCTAssertEqual(try strings("SELECT count(*) FROM source"), ["0"])
        XCTAssertEqual(try strings("SELECT count(*) FROM track"), ["0"])
        XCTAssertTrue(uiState.libraryImportFailureReports.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("0.wav").path))
    }

    func testRemovingASourceKeepsOtherImportFailures() {
        let here = URL(fileURLWithPath: "/Music/Here/a.wav"), beside = URL(fileURLWithPath: "/Music/Here too/b.wav")
        uiState.recordLibraryImportFailures([.init(url: here, message: "x"), .init(url: beside, message: "x")], origin: .menu)
        uiState.removeLibraryImportFailures(at: "/Music/Here")
        XCTAssertEqual(uiState.libraryImportFailureReports.flatMap(\.failures).map(\.url), [beside])
        uiState.removeLibraryImportFailures(at: "/Music/Here too")
        XCTAssertTrue(uiState.libraryImportFailureReports.isEmpty)
    }

    /// Folders in folders wait until theirs is opened.
    func testFoldersOpenOneLevelAtATime() async throws {
        _ = try await open(mode: "referenced")
        try audio("A/Inner/Deep/one.wav")
        try audio("B/two.wav", tone: 0.2)
        _ = try await importFiles([music])
        let page = StoreFolderPage(session: session, browse: try XCTUnwrap(session.browse), playback: .session(session))
        page.start()
        defer { page.stop() }
        for _ in 0..<200 where page.folderNodes.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(page.folderNodes.map(\.entry.path), ["A", "B"])
        XCTAssertEqual(page.folderNodes.map(\.isOpen), [false, nil])
        page.setOpen(true, folder: "A")
        XCTAssertEqual(page.folderNodes.map(\.entry.path), ["A", "A/Inner", "B"])
        page.setOpen(true, folder: "A/Inner")
        XCTAssertEqual(page.folderNodes.map(\.entry.path), ["A", "A/Inner", "A/Inner/Deep", "B"])
        page.select(.folder("A/Inner/Deep"))
        // Folding a folder takes over the selection it hides.
        page.setOpen(false, folder: "A")
        XCTAssertEqual(page.selection, .folder("A"))
        XCTAssertEqual(page.folderNodes.map(\.entry.path), ["A", "B"])
        page.setSourceOpen(false)
        XCTAssertTrue(page.folderNodes.isEmpty)
        XCTAssertEqual(page.selection, .all)
    }
}
