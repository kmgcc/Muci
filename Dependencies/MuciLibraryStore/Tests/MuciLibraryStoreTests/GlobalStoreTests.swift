import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// D8: the global store keeps user choices for external playback only;
/// automatic matches are cache; content nothing points at is collected
/// after the grace period.
@Suite struct GlobalStoreTests {
    func makeStore() throws -> GlobalStore {
        try GlobalStore(rootURL: FileManager.default.temporaryDirectory.appendingPathComponent("global-\(UUID().uuidString)"))
    }

    func count(_ store: GlobalStore, _ sql: String) throws -> Int {
        try store.pool.read { db in try Int.fetchOne(db, sql: sql) ?? 0 }
    }

    @Test func keepsUserChoicesAndRefusesAutomaticOnes() async throws {
        let store = try makeStore()
        try await store.upsertItem(ExternalItem(key: "k", title: "Song", artist: "A", lastSeenAt: 5))
        try await store.upsertItem(ExternalItem(key: "k", album: "Al", lastSeenAt: 3))
        await #expect(throws: CommandError.self) {
            try await store.setValue(key: "k", field: .title, value: .text("X"), source: .network(provider: "p", at: 1))
        }
        await #expect(throws: CommandError.self) {
            try await store.setValue(key: "missing", field: .title, value: .text("X"), source: .user(at: 1))
        }
        try await store.setValue(key: "k", field: .title, value: .text("Mine"), source: .user(at: 1))
        try await store.setValue(key: "k", field: .album, value: nil, source: .user(at: 1))
        try await store.setValue(key: "k", field: .lyricsTimeOffsetMs, value: .integer(250),
                                 source: .network(provider: "p", itemID: "9", userSelected: true, at: 1))

        var selection = try #require(try await store.selection(key: "k"))
        #expect(selection.item == ExternalItem(key: "k", title: "Song", artist: "A", album: "Al", lastSeenAt: 5))
        #expect(selection.values["title"]?.value == .text("Mine"))
        #expect(selection.values["album"] != nil && selection.values["album"]?.value == nil)
        #expect(selection.values["lyricsTimeOffsetMs"]?.provenance.providerItemID == "9")

        try await store.resetValue(key: "k", field: .album)
        selection = try #require(try await store.selection(key: "k"))
        #expect(selection.values["album"] == nil)
    }

    @Test func artworkLyricsAndMotionChoices() async throws {
        let store = try makeStore()
        try await store.upsertItem(ExternalItem(key: "k"))
        let image = try store.storeArtwork(data: Data("png".utf8), ext: "png")
        #expect(try count(store, "SELECT count(*) FROM file_gc") == 1)   // stored, not linked yet
        try await store.setArtwork(key: "k", hash: image, source: .userFile(path: "/a.png", at: 1))
        #expect(try count(store, "SELECT count(*) FROM file_gc") == 0)
        #expect(try store.artworkFileURL(hash: image).map { FileManager.default.fileExists(atPath: $0.path) } == true)

        try await store.setLyrics(key: "k", format: .lrc, text: "[00:01]a", source: .user(at: 1))
        try await store.setLyrics(key: "k", format: .ttml, text: "<tt/>", source: .user(at: 2))
        #expect(try await store.lyrics(key: "k")?.text == "<tt/>")
        // The replaced LRC is inline and gone at once.
        #expect(try count(store, "SELECT count(*) FROM resource WHERE kind = 'lyrics'") == 1)
        try await store.setLyrics(key: "k", format: .ttml, text: nil, source: .user(at: 3))
        #expect(try await store.lyrics(key: "k") == nil)
        #expect(try await store.selection(key: "k")?.resources.map(\.role) == ["artwork", "lyrics.ttml"])
        #expect(try count(store, "SELECT count(*) FROM resource WHERE kind = 'lyrics'") == 0)

        let album = try #require(GlobalStore.albumIdentity(album: "Blue", albumArtist: nil, artist: "Joni feat. X"))
        #expect(album == "named:blue\u{0}joni")
        #expect(GlobalStore.albumIdentity(album: "Blue", albumArtist: nil, artist: "J", appleAlbumID: "42") == "apple:42")
        let video = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mov")
        try Data("video".utf8).write(to: video)
        let motion = try store.storeMotionFile(at: video)
        try await store.setMotionArtwork(owner: album, variant: "square", hash: motion, loopStartMs: 0, loopDurationMs: 900,
                                         source: .userFile(path: video.path, at: 1))
        try await store.setMotionArtwork(owner: album, variant: "tall", hash: nil, source: .user(at: 1))
        #expect(try await store.motionLinks(owner: album).map(\.hash) == [motion, nil])
        await #expect(throws: CommandError.self) {
            try await store.setMotionArtwork(owner: album, variant: "square", hash: motion, source: .network(provider: "apple", at: 1))
        }
        #expect(try count(store, "SELECT count(*) FROM file_gc") == 0)

        // Forgetting the item and the album choice releases both files.
        try await store.removeItem(key: "k")
        try await store.resetMotionArtwork(owner: album)
        #expect(try await store.selection(key: "k") == nil)
        #expect(try count(store, "SELECT count(*) FROM file_gc WHERE state = 'waiting'") == 2)
    }

    @Test func collectsAfterGraceAndKeepsWhatCameBack() async throws {
        let store = try makeStore()
        try await store.upsertItem(ExternalItem(key: "k"))
        let kept = try store.storeArtwork(data: Data("kept".utf8), ext: "jpg")
        let dropped = try store.storeArtwork(data: Data("dropped".utf8), ext: "jpg")
        try await store.setArtwork(key: "k", hash: dropped, source: .user(at: 1))
        try await store.setArtwork(key: "k", hash: kept, source: .user(at: 2))   // releases `dropped`
        let file = try #require(try store.artworkFileURL(hash: dropped))

        let now = LibraryStore.nowMs()
        #expect(try store.collectGarbage(now: now).notDue == 1)
        let inUse = InUseRegistry()
        inUse.acquire(dropped)
        #expect(try store.collectGarbage(now: now + GlobalStore.gcGraceMs + 1, inUse: inUse).heldInUse == [dropped])
        inUse.release(dropped)
        let report = try store.collectGarbage(now: now + GlobalStore.gcGraceMs + 700_000)
        #expect(report.deleted == [dropped])
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try store.artworkFileURL(hash: dropped) == nil)
        #expect(try store.artworkFileURL(hash: kept) != nil)

        // Chosen again before it was due: cancelled, file kept.
        try await store.setArtwork(key: "k", hash: nil, source: .user(at: 3))
        try await store.setArtwork(key: "k", hash: kept, source: .user(at: 4))
        #expect(try count(store, "SELECT count(*) FROM file_gc") == 0)

        // A crash left a file with no row: the orphan scan queues it.
        let orphan = try store.artwork.store(Data("orphan".utf8), ext: "png")
        #expect(try store.scanOrphans(now: now) == 1)
        #expect(try store.collectGarbage(now: now + GlobalStore.gcGraceMs + 1).deleted == [orphan])
    }

    @Test func cacheIsSeparateAndClearable() throws {
        let caches = FileManager.default.temporaryDirectory.appendingPathComponent("caches-\(UUID().uuidString)")
        let cache = ExternalPlaybackCache(bundleIdentifier: "app.test", cachesURL: caches)
        #expect(cache.rootURL.path.hasSuffix("app.test/ExternalPlayback"))
        try Data(count: 10).write(to: try cache.url(for: "match.json"))
        #expect(cache.byteSize() == 10)
        try cache.clear()
        #expect(cache.byteSize() == 0)
        try cache.clear()
    }
}
