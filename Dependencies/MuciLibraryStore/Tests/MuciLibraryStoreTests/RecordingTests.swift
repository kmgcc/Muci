import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// One recording from several places: linked, shown once, taken apart.
@Suite struct RecordingTests {
    private let nas = ServerRecord(id: "NAS", pluginID: "opensubsonic", displayName: "Home", account: "me",
                                   routes: [URL(string: "http://nas.local:4533")!])

    private func remote(_ item: String, _ title: String, album: String = "Record", ms: Int64 = 60_000, bytes: Int64 = 500,
                        format: String = "flac", kbps: Int = 900, artists: [String] = ["A"], artwork: String? = nil) -> ServerSong {
        ServerSong(id: item, title: title, artists: artists, album: album, albumArtists: ["A"], milliseconds: ms,
                   audio: ImportedAudio(format: format, bitrateKbps: kbps, sampleRate: 44_100, bitDepth: 16, channels: 2, isLossless: format == "flac"),
                   bytes: bytes, artworkID: artwork)
    }

    /// A file here that looks like the server's song `item`.
    private func addLocal(_ store: LibraryStore, _ id: String, like item: String, bytes: Int64 = 500, title: String? = nil,
                          availability: String = "available") async throws {
        try await store.pool.write { db in
            let asset = try #require(try String.fetchOne(db, sql: "SELECT media_asset_id FROM media_location WHERE remote_item_id = ?", arguments: [item]))
            try db.execute(sql: """
                INSERT INTO media_asset (id, kind, original_file_name, byte_size, format, sample_rate, channels)
                SELECT ?1, 'file', ?1, ?2, format, sample_rate, channels FROM media_asset WHERE id = ?3
                """, arguments: [id, bytes, asset])
            try db.execute(sql: """
                INSERT INTO media_location (id, media_asset_id, kind, managed_path, is_primary, availability) VALUES (?1, ?1, 'managed', ?1, 1, ?2)
                """, arguments: [id, availability])
            try db.execute(sql: """
                INSERT INTO track (id, media_asset_id, title, artist_display, album_title, album_id, title_sort, duration_ms, availability, added_at, updated_seq, search_seq)
                SELECT ?1, ?1, coalesce(?2, title), artist_display, album_title, album_id, title_sort, duration_ms, ?3, 0, 1, 1 FROM track WHERE media_asset_id = ?4
                """, arguments: [id, title, availability, asset])
            try db.execute(sql: """
                INSERT INTO track_artist (track_id, artist_id, role, position, credited_name)
                SELECT ?1, artist_id, role, position, credited_name FROM track_artist WHERE track_id = (SELECT id FROM track WHERE media_asset_id = ?2)
                """, arguments: [id, asset])
        }
    }

    private func id(_ store: LibraryStore, _ item: String) throws -> String {
        try #require(try store.pool.read { try String.fetchOne($0, sql: """
            SELECT t.id FROM track t JOIN media_location ml ON ml.media_asset_id = t.media_asset_id WHERE ml.remote_item_id = ?
            """, arguments: [item]) })
    }

    private func make(_ songs: [ServerSong]) async throws -> LibraryStore {
        let store = try LibraryStore.create(at: unusedLibraryURL(), name: "L", mode: "managed")
        try await store.saveServer(nas)
        try await store.putServerSongs(songs, server: "NAS")
        return store
    }

    @Test func aLinkedSongIsShownOnceAndSeparatedAgain() async throws {
        let store = try await make([remote("1", "One"), remote("2", "Two")])
        try await addLocal(store, "here", like: "1", bytes: 9)
        let one = try id(store, "1"), two = try id(store, "2")
        #expect(try store.trackSources("here").value.candidates.map(\.id) == [one])
        #expect(try store.trackSources(two).value.candidates.isEmpty)
        let playlist = try await store.pool.write { db in
            try db.execute(sql: "INSERT INTO playlist (id, name, artwork_mode) VALUES ('P', 'P', 'none')")
            for (position, id) in [one, "here", two, one].enumerated() {
                try db.execute(sql: "INSERT INTO playlist_entry (playlist_id, track_id, position, manual) VALUES ('P', ?, ?, 1)", arguments: [id, position])
            }
            return "P"
        }

        try await store.linkRecording([one, "here"])
        #expect(Set(try store.trackIDs(scope: .all, sort: .title).value) == ["here", two], "the file here leads")
        #expect(try store.counts(scope: .all).value.count == 2)
        let artist = try #require(try await store.pool.read { try String.fetchOne($0, sql: "SELECT artist_id FROM track_artist WHERE track_id = ?", arguments: [one]) })
        #expect(Set(try store.trackIDs(scope: .artist(artist), sort: .title).value) == ["here", two])
        #expect(try store.artistDetail(artist).value?.trackCount == 2)
        #expect(try store.playlistTrackIDs(playlist) == [one, "here", two, one], "a playlist keeps what was put in it")
        #expect(try store.folderTracks(.server("NAS", part: nil)).value.count == 2, "a source shows all of its songs")
        let sources = try store.trackSources(one).value
        #expect(sources.versions.map(\.id) == [one, "here"] && sources.versions.first?.place == .server(id: "NAS", name: "Home"))
        #expect(sources.versions.last?.place == .library && sources.candidates.isEmpty)
        #expect(try store.playbackSnapshots(["here"]).value.first?.versions.map(\.id) == [one])

        try await store.separateRecording(one)
        #expect(try store.trackIDs(scope: .all, sort: .title).value.count == 3)
        #expect(try await store.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM recording_version") } == 0)
        // Only the user may undo that.
        try await store.linkRecording([one, "here"], evidence: .content)
        #expect(try store.trackIDs(scope: .all, sort: .title).value.count == 3)
        try await store.linkRecording([one, "here"])
        #expect(try store.trackIDs(scope: .all, sort: .title).value.count == 2)
    }

    @Test func aMissingFileIsPlayableThroughItsServer() async throws {
        let store = try await make([remote("1", "One")])
        try await addLocal(store, "here", like: "1", availability: "missing")
        #expect(try store.trackRows(["here"]).first?.available == false)
        try await store.linkRecording(["here", id(store, "1")])
        #expect(try store.trackRows(["here"]).first?.available == true)
        #expect(try store.trackIDs(scope: .all, sort: .title, playableOnly: true).value == ["here"])
        // The one that led is gone; the other shows itself.
        try await store.pool.write { try $0.execute(sql: "DELETE FROM track WHERE id = 'here'") }
        #expect(try store.trackIDs(scope: .all, sort: .title).value == [id(store, "1")])
    }

    @Test func theOverviewCountsARecordingOnce() async throws {
        let store = try await make([remote("1", "One"), remote("2", "Two", format: "mp3", kbps: 320)])
        try await addLocal(store, "here", like: "1", availability: "missing")
        #expect(try store.librarySummary().value.tracks == 3)
        try await store.linkRecording(["here", id(store, "1")])
        let summary = try store.librarySummary().value
        #expect(summary.tracks == 2 && summary.durationMs == 120_000)
        #expect(summary.playable == 2 && summary.missing == 0, "the server's copy stands in for the missing file")
        #expect(summary.formats.reduce(0) { $0 + $1.count } == 2)
        #expect(try store.counts(scope: .all).value.count == summary.tracks, "the same as the list")
    }

    @Test func albumsAndArtistsAddUpEveryVersionsPlays() async throws {
        let store = try await make([remote("1", "One"), remote("2", "Two"), remote("other", "One", album: "Best of")])
        try await addLocal(store, "here", like: "1")
        let one = try id(store, "1"), two = try id(store, "2"), other = try id(store, "other")
        try await store.linkRecording(["here", one, other])
        for (song, plays) in [("here", 3), (one, 4), (two, 1), (other, 2)] {
            try await store.updateStats([song]) { _, stats in stats.playCount = plays }
        }
        let albums = try store.albums(sortedBy: .title, ascending: true).value
        let record = try #require(albums.first { $0.title == "Record" }), best = try #require(albums.first { $0.title == "Best of" })
        #expect(record.trackCount == 2 && record.durationMs == 120_000)
        #expect(record.plays == AggregateMetric(value: 8, hasData: true), "both copies of One, and Two")
        #expect(best.trackCount == 1 && best.plays.value == 2, "the version on another album counts there")
        let artist = try #require(try store.artists(sortedBy: .name, ascending: true).value.first { $0.name == "A" })
        #expect(artist.trackCount == 2 && artist.albumCount == 1 && artist.durationMs == 120_000)
        #expect(artist.plays.value == 10)
    }

    @Test func onlyIdenticalFilesAreLinkedUnasked() async throws {
        let store = try await make([remote("1", "One"), remote("2", "Two", bytes: 700), remote("3", "Three", bytes: 800, format: "mp3"),
                                    remote("4", "Four", bytes: 900)])
        try await addLocal(store, "same", like: "1")
        try await addLocal(store, "other size", like: "2")
        // A lossy file's size says nothing about its content.
        try await addLocal(store, "lossy", like: "3", bytes: 800)
        try await addLocal(store, "live", like: "4", bytes: 900, title: "Four (Live)")
        #expect(try await store.linkIdenticalSongs(of: "NAS") == 1)
        #expect(try store.trackSources("same").value.versions.count == 2)
        #expect(try await store.linkIdenticalSongs(of: "NAS") == 0)
        // The server has another file under the same ID.
        try await store.putServerSongs([remote("1", "One", ms: 90_000, bytes: 750)], server: "NAS")
        #expect(try await store.linkIdenticalSongs(of: "NAS") == 0)
        #expect(try store.trackSources("same").value.versions.count == 1)
    }

    @Test func theVersionsAServerHasOfASongAreOneRow() async throws {
        let store = try await make([
            remote("mp3", "One", format: "mp3", kbps: 320), remote("cd", "One", album: "Best of"), remote("hi", "ONE", ms: 61_000, kbps: 4000),
            remote("live", "One", album: "Live"), remote("long", "One", ms: 70_000), remote("other", "One", artists: ["B"]),
            remote("two", "Two"),
        ])
        #expect(try await store.linkSongsAlike() == 2)
        #expect(try await store.linkSongsAlike() == 0)
        func shown() throws -> Set<String> { Set(try store.trackIDs(scope: .all, sort: .title).value) }
        let hi = try id(store, "hi"), cd = try id(store, "cd"), mp3 = try id(store, "mp3")
        let apart = try Set(["live", "long", "other", "two"].map { try id(store, $0) })
        #expect(try shown() == apart.union([hi]), "the best one stands for the others")
        #expect(try store.trackRows([hi]).first?.hasVersions == true)
        #expect(try store.hasVersions(id(store, "two")) == false)

        // The user's word outlasts the search, both ways.
        try await store.separateRecording(mp3)
        #expect(try await store.linkSongsAlike() == 0)
        #expect(try shown() == apart.union([hi, mp3]))
        try await store.linkRecording([hi, id(store, "long")])
        try await store.separateFoundRecordings()
        #expect(try shown().contains(id(store, "long")) == false)
        #expect(try store.trackSources(hi).value.versions.count == 3, "joined by hand, with what it had")
        try await store.separateRecording(cd)
        #expect(try shown().contains(cd))

        // A copy here leads; two copies here alone are left alone.
        try await addLocal(store, "here", like: "two", bytes: 1)
        #expect(try await store.linkSongsAlike() == 1)
        #expect(try shown().contains("here"))
        try await store.separateFoundRecordings()
        #expect(try shown().contains(id(store, "two")))
    }

    @Test func otherRecordingsOfASongStayApart() {
        let same: [(String, String)] = [("现场版", "現場"), ("Remastered 2011", "Remaster")]
        for (a, b) in same { #expect(RecordingIdentity.markers(in: a) == RecordingIdentity.markers(in: b)) }
        for title in ["Live at Home", "Remix", "2011 Remaster", "伴奏", "翻唱", "Demo", "Radio Edit", "Taylor’s Version"] {
            #expect(!RecordingIdentity.markers(in: title).isEmpty, "\(title)")
        }
        #expect(RecordingIdentity.markers(in: "Alive\nOlive Tree").isEmpty)
    }

    @Test func songsOfNoAlbumKeepTheirOwnCovers() async throws {
        let store = try await make([remote("1", "One", album: "", artwork: "c1"), remote("2", "Two", album: "", artwork: "c2")])
        #expect(Set(try store.missingServerArtwork("NAS").map(\.id)) == ["c1", "c2"])
    }

    @Test func songsLackingLyricsOrACoverAreLookedUpOnce() async throws {
        let store = try await make([remote("1", "One"), remote("2", "Two"), remote("3", "Three"), remote("4", "Four")])
        let one = try id(store, "1"), two = try id(store, "2"), three = try id(store, "3"), four = try id(store, "4")
        #expect(Set(try store.incompleteServerSongs("NAS")) == [one, two, three, four])

        let hash = try store.storeArtwork(data: Data([0xFF, 0xD8, 1]), ext: "jpg")
        try await store.fillServerArtwork([one, two], hash: hash, server: "NAS")
        _ = try await store.fillLyrics(one, format: .ttml, text: "<tt/>", source: .network(provider: "NAS", at: 1))
        #expect(Set(try store.incompleteServerSongs("NAS")) == [two, three, four], "a cover without lyrics is not enough")

        try store.enqueueJobs([JobRequest(kind: .enrichTrack, target: .track(two))])
        let job = try #require(try store.claimJob([.enrichTrack], generation: "g"))
        try store.finishJob(job.id, generation: "g")
        #expect(Set(try store.incompleteServerSongs("NAS")) == [three, four], "nothing found is an answer")

        try await store.linkRecording([three, four], evidence: .user)
        #expect(try store.incompleteServerSongs("NAS").count == 1, "versions of one recording are one song")
    }

    @Test func anAlbumTakesOneCoverFromItsServer() async throws {
        let store = try await make([remote("1", "One", artwork: "c1"), remote("2", "Two", artwork: "c2"), remote("3", "Three", album: "Other")])
        let wanted = try store.missingServerArtwork("NAS")
        #expect(wanted.count == 1 && wanted.first?.trackIDs.count == 2)
        let one = try id(store, "1"), two = try id(store, "2")
        let hash = try store.storeArtwork(data: Data([0xFF, 0xD8, 1]), ext: "jpg")
        try await store.setArtwork(.track(one), hash: nil, source: .user(at: 1))
        #expect(try store.missingServerArtwork("NAS").first?.trackIDs == [two], "a cover the user removed stays away")
        #expect(try store.missingServerArtwork("NAS").first?.id == "c1", "the first song's, whichever lacks one")
        try await store.fillServerArtwork([one, two], hash: hash, server: "NAS")
        #expect(try store.trackRows([one, two]).map(\.hasArtwork) == [false, true])
        #expect(try store.missingServerArtwork("NAS").isEmpty)
        #expect(try store.serverItems(of: one) == [ServerItem(serverID: "NAS", itemID: "1", artworkID: "c1")])
    }
}
