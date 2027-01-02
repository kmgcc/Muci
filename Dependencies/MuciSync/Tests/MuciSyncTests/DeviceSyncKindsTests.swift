import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore
@testable import MuciSync

private extension Mac {
    /// Heard once, as the App writes it down.
    func play(_ item: Int, at time: Int64, uuid: String = UUID().uuidString) async throws {
        let track = try track(item), server = try server
        var details = PlaybackEventDetails()
        details.remote = .init(serverID: server, itemID: "\(item)")
        try await store.updateStats([track], event: PlaybackEventInput(trackID: track, playedAt: time, playedMs: 5000, durationMs: 9000, outcome: "completed", details: details, eventUUID: uuid)) {
            $1.playCount += 1
            $1.completePlayCount += 1
            $1.totalPlayedMs += 5000
            $1.lastPlayedAt = time
            $1.lastCompletedAt = time
        }
    }

    func stats(_ item: Int) throws -> TrackStats { try store.trackStats([track(item)])[track(item)] ?? TrackStats() }

    func items(_ tracks: [String]) throws -> [String] {
        try store.pool.read { db in
            try tracks.compactMap { try String.fetchOne(db, sql: "SELECT remote_item_id FROM media_location JOIN track t USING (media_asset_id) WHERE t.id = ?", arguments: [$0]) }
        }
    }

    func playlist(_ remote: String) throws -> String {
        try #require(try store.pool.read { try String.fetchOne($0, sql: "SELECT playlist_id FROM server_playlist WHERE remote_playlist_id = ?", arguments: [remote]) })
    }
}

@Suite struct DeviceSyncKindsTests {
    private func macs(_ count: Int = 2) async throws -> [Mac] {
        var result: [Mac] = []
        for connection in try await Services.make(count) { result.append(try await Mac(connection)) }
        return result
    }

    // MARK: Listening

    @Test func countsOfAllMacsAddUp() async throws {
        let macs = try await macs(3), (a, b, c) = (macs[0], macs[1], macs[2])
        for time in 1...3 { try await a.play(1, at: Int64(time) * 1000) }
        for time in 4...5 { try await b.play(1, at: Int64(time) * 1000) }
        try await settle(a, b, c)
        #expect(try c.stats(1).playCount == 5 && c.stats(1).totalPlayedMs == 25_000 && c.stats(1).lastPlayedAt == 5000)
        // Heard on two at the same time.
        try await a.play(1, at: 6000)
        try await c.play(1, at: 7000)
        try await settle(a, b, c)
        #expect(try b.stats(1).playCount == 7 && b.stats(1).lastPlayedAt == 7000)
        #expect(try await b.store.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM playback_event") } == 7)
    }

    @Test func connectingAgainCountsNothingTwice() async throws {
        let macs = try await macs(), (a, b) = (macs[0], macs[1])
        for time in 1...3 { try await a.play(1, at: Int64(time) * 1000) }
        try await b.play(1, at: 9000)
        try await settle(a, b)
        let sync = try #require(try a.store.deviceSyncs().first)
        try await a.store.removeDeviceSync("S")
        try await a.play(1, at: 10_000)
        try await a.store.saveDeviceSync(DeviceSync(id: "S", kind: "test", serverID: sync.serverID, url: sync.url, deviceID: "D2", epoch: sync.epoch))
        try await settle(a, b)
        #expect(try a.stats(1).playCount == 5 && b.stats(1).playCount == 5)
    }

    @Test func aResetHoldsEverywhere() async throws {
        let macs = try await macs(), (a, b) = (macs[0], macs[1])
        try await a.play(1, at: 1000)
        try await b.play(1, at: 2000)
        try await settle(a, b)
        try await b.store.resetStats([b.track(1)])
        try await settle(a, b)
        #expect(try a.stats(1).playCount == 0 && a.stats(1).lastPlayedAt == nil)
        try await a.play(1, at: LibraryStore.nowMs() + 1000)
        try await settle(a, b)
        #expect(try b.stats(1).playCount == 1)
    }

    @Test func aDislikeComesAlongAndALikeWaitsForTheServer() async throws {
        let macs = try await macs(), (a, b) = (macs[0], macs[1])
        try await a.store.setLike([a.track(1)], .disliked)
        try await settle(a, b)
        #expect(try b.stats(1).like == .disliked && b.stats(1).likeChangedAt == a.stats(1).likeChangedAt)
        try await b.store.setLike([b.track(1)], .none)
        try await settle(a, b)
        #expect(try a.stats(1).like == .none)
        try await a.store.setLike([a.track(2)], .liked)
        try await a.sync()
        try await b.sync()
        // The music server says so, not this service.
        #expect(try b.stats(2).like == .none)
        try await b.store.setLike([b.track(2)], .liked)
        try await settle(a, b)
        #expect(try b.stats(2).likeChangedAt == a.stats(2).likeChangedAt)
    }

    @Test func aPlayOfASongThatComesLaterFindsIt() async throws {
        let macs = try await macs(), (a, b) = (macs[0], macs[1])
        try await a.list(1...6)
        try await a.play(6, at: 1000, uuid: "U6")
        try await a.sync()
        try await b.sync()
        #expect(try await b.store.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM playback_event WHERE track_id IS NULL") } == 1)
        try await b.list(1...6)
        try await settle(a, b)
        #expect(try b.stats(6).playCount == 1)
        // Taken out of the history on one Mac, it is gone on both.
        try await b.store.deletePlaybackHistory(trackIDs: [b.track(6)])
        try await settle(a, b)
        #expect(try a.store.playbackHistory().isEmpty)
    }

    // MARK: Order

    @Test func anOrderKeepsWhatOnlyOneMacHas() async throws {
        let macs = try await macs(), (a, b) = (macs[0], macs[1])
        try await a.list(1...6)
        let all = OrderScope(type: "allSongs")
        try await a.store.setCustomOrder(all, itemIDs: [6, 4, 5, 3, 1, 2].map { try a.track($0) })
        try await a.sync()
        try await b.sync()
        #expect(try b.items(b.store.customOrder(all)).filter { Int($0)! < 5 } == ["4", "3", "1", "2"])
        // Changed where two songs are missing: they keep their place.
        try await b.store.setCustomOrder(all, itemIDs: [1, 2, 3, 4].map { try b.track($0) })
        try await b.sync()
        try await a.sync()
        #expect(try a.items(a.store.customOrder(all)) == ["6", "1", "5", "2", "3", "4"])
        try await b.list(1...6)
        try await settle(a, b)
        #expect(try b.items(b.store.customOrder(all)) == ["6", "1", "5", "2", "3", "4"])
    }

    @Test func sortChoicesAndTrackNumbersComeAlong() async throws {
        let macs = try await macs(), (a, b) = (macs[0], macs[1])
        let album = try a.id("album", of: 1)
        try await a.store.setCollectionOrder(.album(album), sortKey: "title", ascending: false)
        try await a.store.setAlbumCatalogOrder(album, order: [a.track(4), a.track(1)], numbers: [a.track(4): 1, a.track(1): 2])
        try await settle(a, b)
        #expect(try b.items(b.store.customOrder(.album(b.id("album", of: 1)))) == ["4", "1"])
    }

    /// Which of two albums of one title came first differs between Macs, and
    /// with it how each library names them.
    @Test func albumsOfOneTitleAreToldApartByTheirArtist() async throws {
        let macs = try await macs(), (a, b) = (macs[0], macs[1])
        func song(_ id: Int, _ artist: String) -> ServerSong {
            ServerSong(id: "\(id)", title: "Song \(id)", artists: [artist], album: "Live", albumArtists: [artist], milliseconds: 1000, bytes: 1000)
        }
        _ = try await a.store.putServerSongs([song(21, "One"), song(22, "Two")], server: a.server)
        _ = try await b.store.putServerSongs([song(22, "Two")], server: b.server)
        _ = try await b.store.putServerSongs([song(21, "One")], server: b.server)
        try await a.store.setAlbumMetadata([a.id("album", of: 21)], [.description: .text("By One")], source: .user(at: 5))
        try await a.store.setAlbumMetadata([a.id("album", of: 22)], [.description: .text("By Two")], source: .user(at: 5))
        try await settle(a, b)
        for (item, text) in [(21, "By One"), (22, "By Two")] {
            let album = try b.id("album", of: item)
            #expect(try await b.store.pool.read {
                try String.fetchOne($0, sql: "SELECT value FROM metadata_value WHERE entity_type = 'album' AND entity_id = ? AND field = 'description'", arguments: [album])
            } == text)
        }
        #expect(try await b.store.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM device_sync_record WHERE is_waiting = 1") } == 0)
    }

    // MARK: Recordings and removals

    @Test func whatTheUserJoinedOrTookApartStaysSo() async throws {
        let macs = try await macs(), (a, b) = (macs[0], macs[1])
        try await a.store.linkRecording([a.track(1), a.track(2), a.track(3)])
        try await settle(a, b)
        #expect(try b.store.trackSources(b.track(1)).value.versions.count == 3)
        try await b.store.separateRecording(b.track(3))
        try await settle(a, b)
        #expect(try a.store.trackSources(a.track(1)).value.versions.count == 2 && a.store.trackSources(a.track(3)).value.versions.count <= 1)
        try await a.store.linkRecording([a.track(3), a.track(1)])
        try await settle(a, b)
        #expect(try b.store.trackSources(b.track(3)).value.versions.count == 3)
    }

    @Test func aRemovedSongIsRemovedEverywhere() async throws {
        let macs = try await macs(), (a, b) = (macs[0], macs[1])
        try await a.setTitle(2, "Edited")
        try await settle(a, b)
        try await a.store.removeTracks([a.track(2)])
        try await settle(a, b)
        #expect(try b.store.librarySummary().value.tracks == 3)
        try await b.list(1...4)
        #expect(try b.store.librarySummary().value.tracks == 3)
    }

    @Test func aPlaylistsOwnCoverAndMatchesComeAlong() async throws {
        let macs = try await macs(), (a, b) = (macs[0], macs[1])
        for mac in macs { try await mac.store.putServerPlaylist(ServerPlaylist(id: "P", name: "Mine", items: ["1", "2"]), server: mac.server) }
        let cover = try a.store.storeArtwork(data: png, ext: "png")
        try await a.store.setArtwork(.playlist(a.playlist("P")), hash: cover, source: .user(at: 1))
        let track = try a.track(1)
        try await a.store.pool.write { try $0.execute(sql: "INSERT INTO track_external_id (owner_id, provider, value) VALUES (?, 'qq', 'M1')", arguments: [track]) }
        try await settle(a, b)
        #expect(try b.store.resourceLinks(.playlist(b.playlist("P"))).contains { $0.role == "playlist.custom" && $0.hash == cover })
    }

    // MARK: Videos and measurements

    @Test func aVideoItsLoopAndItsPlaceInTheSongComeAlong() async throws {
        let macs = try await macs(), (a, b) = (macs[0], macs[1])
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        try Data(repeating: 7, count: 300_000).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let video = try a.store.storeMotionFile(at: file, width: 1920, height: 1080, durationMs: 200_000)
        try await a.store.setMotionArtwork(.track(a.track(1)), variant: "mv", hash: video, loopStartMs: 1500, loopDurationMs: 8000, source: .user(at: 1))
        let song = try #require(try a.store.analysisTarget(server: a.server, item: "1"))
        #expect(try a.store.recordAlignment(song.target, motionHash: video, algorithmVersion: 1, offsetMs: -420, matched: true, confidence: nil))
        #expect(try a.store.recordAnalysis(song.target, kind: "loudness.stream", algorithmVersion: 3, values: Data(#"{"lufs":-9}"#.utf8)))
        try await settle(a, b)
        #expect(try Data(contentsOf: #require(try b.store.motionFileURL(hash: video))) == Data(contentsOf: file))
        #expect(try b.store.alignment(trackID: b.track(1), motionHash: video, currentVersion: 1).record?.offsetMs == -420)
        guard case .current = try b.store.analysis(trackID: b.track(1), kind: "loudness.stream", currentVersion: 3) else { return #expect(Bool(false)) }
        try await b.store.resetMotionArtwork(.track(b.track(1)))
        try await settle(a, b)
        #expect(try a.store.motionLinks(.track(a.track(1))).isEmpty)
    }

    @Test func aMeasurementOfAnotherFileIsLeftAlone() async throws {
        let macs = try await macs(), (a, b) = (macs[0], macs[1])
        let asset = try b.track(1)
        try await b.store.pool.write { try $0.execute(sql: "UPDATE media_asset SET byte_size = 77 WHERE id = (SELECT media_asset_id FROM track WHERE id = ?)", arguments: [asset]) }
        try a.store.recordAnalysis(#require(try a.store.analysisTarget(server: a.server, item: "1")).target, kind: "loudness.stream", algorithmVersion: 3, values: Data("{}".utf8))
        try await a.sync()
        try await b.sync()
        #expect(try b.store.analysis(trackID: b.track(1), kind: "loudness.stream", currentVersion: 3) == .missing)
        // Measured here with a newer method: this one stays, and is sent.
        try b.store.recordAnalysis(#require(try b.store.analysisTarget(server: b.server, item: "1")).target, kind: "loudness.stream", algorithmVersion: 4, values: Data("{}".utf8))
        #expect(try await b.sync().sent == 1)
    }

    // MARK: The first time

    @Test func whatTheFirstRoundMovesIsKnownBefore() async throws {
        let macs = try await macs(), (a, b) = (macs[0], macs[1])
        let cover = try a.store.storeArtwork(data: png, ext: "png")
        for song in 1...3 { try await a.store.setArtwork(.track(a.track(song)), hash: cover, source: .user(at: 1)) }
        func outlook(_ mac: Mac) async throws -> DeviceSyncOutlook {
            try await DeviceSyncRound("S", in: mac.store, with: mac.service) { _ in false }.outlook()
        }
        let first = try await outlook(a)
        #expect(first.leaving == 3 && first.leavingBytes == Int64(png.count) && first.arriving == 0)
        try await a.sync()
        try await b.setTitle(4, "B")
        let second = try await outlook(b)
        #expect(second.leaving == 1 && second.arriving == 3 && second.arrivingBytes == Int64(png.count))
        // Nothing was taken in yet.
        #expect(try b.store.resourceLinks(.track(b.track(1))).isEmpty)
        try await settle(a, b)
    }

    @Test func theServersOwnLyricsTakeThePlaceOfFoundOnes() async throws {
        let macs = try await macs(), (a, b) = (macs[0], macs[1])
        try await a.store.setLyrics(a.track(1), format: .lrc, text: "found", source: online())
        try await settle(a, b)
        #expect(try a.store.songsWithFoundLyrics(server: a.server, limit: 5) == [a.track(1)])
        #expect(try await a.store.fillLyrics(a.track(1), format: .ttml, text: "server", source: .network(provider: a.server, at: 2), replacingEarlier: true) == .written)
        try await a.sync()
        try await b.sync()
        #expect(try a.lyrics(1) == "server" && b.lyrics(1) == nil)
        // What it sent itself comes back once.
        try await a.sync()
        #expect(try await a.sync().isEmpty)
    }
}
