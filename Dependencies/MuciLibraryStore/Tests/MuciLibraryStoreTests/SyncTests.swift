import Foundation
import GRDB
import Synchronization
import Testing
@testable import MuciLibraryStore

/// Format from the extension, length from the size, title from the first
/// line: enough to tell an edited song from another one.
private struct FakeReader: SyncReader, ImportPreparer {
    func isImportable(_ url: URL) -> Bool { ["flac", "ncm"].contains(url.pathExtension) }
    func probe(_ url: URL) async -> (format: String?, durationMs: Int64)? {
        ImportFileStat.of(url).map { (url.pathExtension, $0.size / 100) }
    }
    private static func title(_ url: URL) -> String {
        guard let data = FileManager.default.contents(atPath: url.path) else { return "" }
        return String(decoding: data.prefix { $0 != 10 }, as: UTF8.self)
    }
    func read(_ request: SyncReadRequest, in store: LibraryStore) async throws -> SyncReading? {
        let size = ImportFileStat.of(request.url)?.size ?? 0
        return SyncReading(audio: ImportedAudio(format: "flac"), tracks: request.tracks.map {
            ImportedTrack(id: $0.id, durationMs: size / 100, values: [ImportedValue(.title, .text(Self.title(request.url)), .embedded(at: 1))])
        }, fields: [.title, .artist])
    }
    func prepare(_ request: ImportRequest, in store: LibraryStore) async throws -> PreparedImport {
        let file = request.file
        let place = ImportedLocation(sourceID: file.sourceID, relativePath: file.sourceID == nil ? nil : file.relativePath, bookmark: nil, path: file.url.path, stat: file.stat)
        if let match = request.match { return .reuse(ImportReuse(assetID: match.assetID, trackIDs: match.trackIDs, location: place)) }
        return .media(ImportedMedia(
            placement: .referenced(place, companions: []), originalFileName: file.url.lastPathComponent, audio: ImportedAudio(format: "flac"),
            tracks: [ImportedTrack(durationMs: file.size / 100, values: [ImportedValue(.title, .text(Self.title(file.url)), .embedded(at: 1))])]))
    }
}

/// A library with one folder source on real files. `SYNC_TEST_ROOT` puts
/// them on another volume (an exFAT image: no `fsgetpath`, so a file moved
/// out of the source reads as missing).
private final class Fixture {
    let base: URL, folder: URL, store: LibraryStore, source: String
    let reader = FakeReader()

    init(_ songs: [String]) async throws {
        base = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SYNC_TEST_ROOT"] ?? FileManager.default.temporaryDirectory.path)
            .appendingPathComponent("sync-\(UUID().uuidString)")
        folder = base.appendingPathComponent("Music")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        store = try LibraryStore.create(at: FileManager.default.temporaryDirectory.appendingPathComponent("synclib-\(UUID().uuidString)"), name: "T")
        source = try await store.addSource(SourceInput(kind: .directory, displayName: "Music", bookmark: nil, path: folder.path))
        for (index, song) in songs.enumerated() { try write(song, size: 100_000 + index * 5_000) }
        try await sync()
    }

    deinit {
        try? FileManager.default.removeItem(at: base)
        try? FileManager.default.removeItem(at: store.rootURL)
    }

    func url(_ path: String) -> URL { folder.appendingPathComponent(path) }

    func write(_ path: String, size: Int, title: String? = nil, atomic: Bool = false) throws {
        let url = url(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var data = Data((title ?? url.deletingPathExtension().lastPathComponent).utf8) + [10]
        data.append(Data(repeating: UInt8(truncatingIfNeeded: size), count: size - data.count))
        try data.write(to: url, options: atomic ? .atomic : [])
    }

    func move(_ from: String, _ to: String) throws {
        try FileManager.default.createDirectory(at: url(to).deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: url(from), to: url(to))
    }

    @discardableResult
    func sync(_ dirty: DirtyFolders = .all, roots: [String: URL]? = nil) async throws -> SyncPlan {
        let plan = try await store.planSync(source: source, roots: roots ?? [source: folder], dirty: dirty, reader: reader)
        try await store.applySync(plan)
        if !plan.newFiles.isEmpty {
            _ = try await store.importFiles(from: ListedFiles(plan.newFiles), to: ImportDestination(isManual: false), preparer: reader)
        }
        return plan
    }

    struct Song: Equatable { var path: String?, availability: String, id: String }
    func songs() throws -> [String: Song] {
        try store.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT t.id, t.title, t.availability, ml.relative_path FROM track t JOIN media_location ml ON ml.media_asset_id = t.media_asset_id AND ml.is_primary = 1")
                .reduce(into: [:]) { $0[$1["title"]] = Song(path: $1["relative_path"], availability: $1["availability"], id: $1["id"]) }
        }
    }
}

@Suite struct SyncTests {
    /// v1 called the sound of an .mp4 M4A; saved over, it is the same song.
    @Test func containersOfOneFamilyAreOneFormat() {
        func location(_ format: String?) -> KnownLocation {
            KnownLocation(id: "l", path: "a", stat: ImportFileStat(volumeUUID: nil, fileID: 0, size: 1, mtimeNs: 1), format: format, durationMs: 1)
        }
        #expect(location("M4A").hasFormat("MP4"))
        #expect(location("aif").hasFormat("AIFF"))
        #expect(location(nil).hasFormat("flac") && location("flac").hasFormat(nil))
        #expect(!location("M4A").hasFormat("FLAC"))
    }

    /// A sheet that comes later names the whole songs beside it, until one
    /// of them is made from it.
    @Test func findsWholeSongsBesideANewSheet() async throws {
        let f = try await Fixture(["a/disc.flac", "b/other.flac"])
        try f.write("a/disc.cue", size: 200)
        #expect(try await f.sync().splitCandidates.map(\.file.relativePath) == ["a/disc.flac"])
        #expect(try await f.sync(DirtyFolders(folders: ["b"])).splitCandidates.isEmpty)
        let id = try #require(try f.songs()["disc"]?.id), source = f.source
        try await f.store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO media_companion (media_asset_id, role, source_id, relative_path, size, mtime_ns)
                SELECT media_asset_id, 'cue', ?, 'a/disc.cue', 200, 0 FROM track WHERE id = ?
                """, arguments: [source, id])
        }
        #expect(try await f.sync().splitCandidates.isEmpty)
    }

    /// design §12.4 on real files, in one pass over the source and again
    /// with only the two folders that changed.
    @Test(arguments: [DirtyFolders.all, DirtyFolders(folders: ["a", "b"])])
    func classifiesRealFileOperations(_ dirty: DirtyFolders) async throws {
        let f = try await Fixture((1...8).map { "a/\($0).flac" } + ["b/x.flac", "c/still.flac"])
        let before = try f.songs()
        #expect(before.count == 10)
        #expect(try await f.sync().isEmpty, "nothing changed")

        try f.move("a/1.flac", "a/1 renamed.flac")
        try f.move("a/2.flac", "b/2.flac")
        let handle = try FileHandle(forUpdating: f.url("a/3.flac")); try handle.seekToEnd(); try handle.write(contentsOf: Data([1, 2])); try handle.close()
        try f.write("a/4.flac", size: 115_000 + 20, title: "4 edited", atomic: true)   // a tag editor: new file, same audio
        try f.write("a/5.flac", size: 400_000, title: "other", atomic: true)           // another song saved over it
        try FileManager.default.removeItem(at: f.url("a/6.flac"))
        try f.write("a/7 new.flac", size: 500_000)
        try FileManager.default.moveItem(at: f.url("a/8.flac"), to: f.base.appendingPathComponent("8.flac"))
        try await f.sync(dirty)

        let after = try f.songs()
        #expect(after["1"] == .init(path: "a/1 renamed.flac", availability: "available", id: before["1"]!.id))
        #expect(after["2"] == .init(path: "b/2.flac", availability: "available", id: before["2"]!.id))
        #expect(after["3"]?.availability == "available")
        #expect(after["4 edited"]?.id == before["4"]!.id, "the song keeps its ID and shows its new tags")
        #expect(after["5"] == .init(path: nil, availability: "missing", id: before["5"]!.id))
        #expect(after["other"]?.path == "a/5.flac")
        #expect(after["6"]?.availability == "missing")
        #expect(after["7 new"]?.path == "a/7 new.flac")
        #expect(after["still"] == before["still"])
        if ProcessInfo.processInfo.environment["SYNC_TEST_ROOT"] == nil {
            #expect(after["8"] == .init(path: nil, availability: "available", id: before["8"]!.id), "left the source, still plays")
        }
        #expect(after.count == 12)
        #expect(try await f.sync().isEmpty, "a second look finds nothing")
    }

    @Test func swappedNamesAndRenamedFolders() async throws {
        let f = try await Fixture(["a/1.flac", "a/2.flac", "a/deep/3.flac"])
        let before = try f.songs()
        try f.move("a/1.flac", "a/t"); try f.move("a/2.flac", "a/1.flac"); try f.move("a/t", "a/2.flac")
        try await f.sync(DirtyFolders(folders: ["a"]))
        #expect(try f.songs()["1"]?.path == "a/2.flac")
        #expect(try f.songs()["2"]?.path == "a/1.flac")

        try f.move("a", "z")
        try await f.sync(DirtyFolders(trees: ["a", "z"]))
        let after = try f.songs()
        #expect(after["3"]?.path == "z/deep/3.flac")
        #expect(after.mapValues(\.id) == before.mapValues(\.id))
        #expect(after.values.allSatisfy { $0.availability == "available" })
    }

    @Test func missingFileComesBackAndHardLinksCountOnce() async throws {
        let f = try await Fixture(["1.flac", "2.flac"])
        let before = try f.songs()
        try FileManager.default.moveItem(at: f.url("1.flac"), to: f.base.appendingPathComponent(".hidden"))
        try FileManager.default.removeItem(at: f.base.appendingPathComponent(".hidden"))
        try await f.sync()
        #expect(try f.songs()["1"]?.availability == "missing")
        // Restored from a backup: a new file of the same content and name.
        try f.write("back/1.flac", size: 100_000)
        try await f.sync(DirtyFolders(folders: ["back"]))
        #expect(try f.songs()["1"] == .init(path: "back/1.flac", availability: "available", id: before["1"]!.id))
        try FileManager.default.linkItem(at: f.url("2.flac"), to: f.url("back/2.flac"))
        #expect(try await f.sync().isEmpty)
        #expect(try f.songs().count == 2)
    }

    @Test func offlineSourceLosesNothingAndReturns() async throws {
        let f = try await Fixture(["1.flac", "2.flac"])
        let before = try f.songs()
        let away = f.base.appendingPathComponent("away")
        try FileManager.default.moveItem(at: f.folder, to: away)
        await #expect(throws: SyncError.rootMissing) { try await f.sync() }
        try await f.store.markSourceUnavailable(f.source, isDenied: false)
        #expect(try f.songs().values.allSatisfy { $0.availability == "volumeUnavailable" })
        #expect(try f.store.syncSources().first?.status == "offline")

        // The user points the source at the folder's new place.
        try await f.store.setSourceRoot(f.source, url: away, bookmark: nil)
        let plan = try await f.sync(roots: [f.source: away])
        #expect(plan.newFiles.isEmpty && plan.foundCount == 2)
        #expect(try f.songs() == before)
        #expect(try await f.store.pool.read { try String.fetchOne($0, sql: "SELECT last_known_path FROM media_location WHERE relative_path = '1.flac'") } == away.path + "/1.flac")
    }

    @Test func unreadableFolderIsNotMissing() async throws {
        let f = try await Fixture(["a/1.flac", "b/2.flac"])
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: f.url("a").path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.url("a").path) }
        try await f.sync()
        #expect(try f.songs()["1"]?.availability == "permissionDenied")
        #expect(try f.songs()["2"]?.availability == "available")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.url("a").path)
        try await f.sync(DirtyFolders(trees: ["a"]))
        #expect(try f.songs()["1"]?.availability == "available")
    }

    @Test func excludedFoldersAndRemovedSongsStayOut() async throws {
        let f = try await Fixture(["a/1.flac", "b/2.flac", "3.flac"])
        let before = try f.songs()
        try await f.store.setExcludedPaths(f.source, ["a"])
        try await f.store.removeTracks([before["3"]!.id])
        #expect(try await f.sync().isEmpty)
        #expect(try f.songs()["1"]?.availability == "missing")
        try await f.store.setExcludedPaths(f.source, [])
        try await f.sync(DirtyFolders(trees: ["a"]))
        #expect(try f.songs()["1"] == before["1"])
        #expect(try f.songs()["3"] == nil)
    }

    /// A removed song stays out only while its file keeps its place.
    @Test func aRemovedSongPutBackIsWantedAgain() async throws {
        let f = try await Fixture(["1.flac", "2.flac", "3.flac"])
        let before = try f.songs()
        func rules() throws -> Int { try f.store.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM ignore_rule") ?? 0 } }
        // As the Trash does: the file goes on elsewhere on its disk.
        let trash = f.base.appendingPathComponent(".Trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        func discard(_ name: String) throws { try FileManager.default.moveItem(at: f.url(name), to: trash.appendingPathComponent(name)) }
        func putBack(_ name: String) throws { try FileManager.default.moveItem(at: trash.appendingPathComponent(name), to: f.url(name)) }

        // Discarded, then removed.
        try discard("1.flac")
        try await f.store.removeTracks([before["1"]!.id])
        #expect(try rules() == 0)
        try putBack("1.flac")
        #expect(try await f.sync().newFiles.map(\.relativePath) == ["1.flac"])

        // Removed, then discarded. Renamed in its folder it stays out.
        try await f.store.removeTracks([before["2"]!.id])
        try f.move("2.flac", "two.flac")
        let plan = try await f.sync()
        #expect(!plan.newFiles.contains { $0.relativePath == "two.flac" } && plan.ignoredCount == 1)
        #expect(try rules() == 1)
        try f.move("two.flac", "2.flac")
        try discard("2.flac")
        try await f.sync()
        #expect(try rules() == 0)
        try putBack("2.flac")
        #expect(try await f.sync().newFiles.contains { $0.relativePath == "2.flac" })

        // Discarded by the app, here just before its turn.
        let asset = try #require(try await f.store.pool.read { try String.fetchOne($0, sql: "SELECT media_asset_id FROM track WHERE id = ?", arguments: [before["3"]!.id]) })
        try await f.store.removeTracks([before["3"]!.id], trash: [asset: f.url("3.flac")])
        #expect(try rules() == 1)
        try discard("3.flac")
        try f.store.runFileOperations()
        #expect(try rules() == 0)
    }

    @Test func playlistFollowsItsFolder() async throws {
        let f = try await Fixture(["a/1.flac", "a/2.flac", "b/3.flac"])
        let playlist = try await f.store.createPlaylist(name: "P")
        try await f.store.bindPlaylist(playlist, toSource: f.source, folder: "a")
        func members() throws -> Set<String> {
            let ids = Set(try f.store.pool.read { try String.fetchAll($0, sql: "SELECT track_id FROM playlist_entry WHERE playlist_id = ?", arguments: [playlist]) })
            return Set(try f.songs().filter { ids.contains($0.value.id) }.keys)
        }
        #expect(try members() == ["1", "2"])
        try f.move("a/1.flac", "b/1.flac"); try f.move("b/3.flac", "a/3.flac")
        try FileManager.default.removeItem(at: f.url("a/2.flac"))
        try await f.sync()
        #expect(try members() == ["2", "3"], "a missing song stays, a moved one leaves")
    }

    @Test func looseFilesAreFollowed() async throws {
        let f = try await Fixture(["1.flac"])
        let single = f.base.appendingPathComponent("single.flac")
        try FileManager.default.copyItem(at: f.url("1.flac"), to: single)
        try Data("single\n".utf8 + [UInt8](repeating: 3, count: 70_000)).write(to: single)
        let id = try await f.store.addSource(SourceInput(kind: .file, displayName: "single", bookmark: nil, path: single.path))
        _ = try await f.store.importFiles(from: ListedFiles([ScannedFile(url: single, sourceID: id, relativePath: "single.flac")!]),
                                          to: ImportDestination(isManual: true), preparer: f.reader)
        #expect(try f.store.looseFileFolders() == [f.base.path])
        let roots = [f.source: f.folder]
        #expect(try await f.store.planLooseFiles(roots: roots, reader: f.reader).isEmpty)

        let renamed = f.base.appendingPathComponent("renamed.flac")
        try FileManager.default.moveItem(at: single, to: renamed)
        try await f.store.applySync(try await f.store.planLooseFiles(roots: roots, reader: f.reader))
        #expect(try f.songs()["single"]?.path == "renamed.flac")
        #expect(try f.store.syncSources().first { $0.id == id }?.path?.hasSuffix(renamed.path) == true)

        // Into the folder source: it belongs there now.
        try FileManager.default.moveItem(at: renamed, to: f.url("renamed.flac"))
        try await f.store.applySync(try await f.store.planLooseFiles(roots: roots, reader: f.reader))
        #expect(try f.store.syncSources().map(\.id) == [f.source])
        #expect(try await f.sync().isEmpty)
        #expect(try f.songs()["single"]?.availability == "available")
    }

    @Test func cursorIsSavedWithTheChanges() async throws {
        let f = try await Fixture(["1.flac"])
        try FileManager.default.removeItem(at: f.url("1.flac"))
        let plan = try await f.store.planSync(source: f.source, roots: [f.source: f.folder], reader: f.reader)
        try await f.store.applySync(plan, cursor: SyncCursor(sourceIDs: [f.source], eventID: 42, historyUUID: "U"))
        #expect(try f.store.syncSources().first?.lastEventID == 42)
        let seq = try f.store.changeSeq()
        // Applying it again changes nothing but still moves the cursor.
        let again = try await f.store.applySync(plan, cursor: SyncCursor(sourceIDs: [f.source], eventID: 43, historyUUID: "U"))
        #expect(again == nil)
        #expect(try f.store.changeSeq() == seq)
        #expect(try f.store.syncSources().first?.lastEventID == 43)
    }

    /// A folder that is not there can be waited for.
    @Test func aFolderPutBackIsReported() async throws {
        let f = try await Fixture(["a/1.flac"])
        let volume = try #require(DeviceVolume(containing: f.folder))
        let root = try #require(DeviceVolume.path(of: f.folder))
        guard volume.historyUUID != nil else { return }
        func shell(_ script: String) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", script]
            process.currentDirectoryURL = f.folder
            try process.run(); process.waitUntilExit()
        }
        try shell("mkdir away; mv a away/a")
        try await Task.sleep(for: .seconds(1))
        let isBack = Mutex(false)
        let stream = try #require(VolumeEventStream(volume: volume, folders: [root + "/a"], since: nil, latency: 0.1) { batch in
            if batch.events.contains(where: { $0.path == root + "/a" && $0.concernsTree }) { isBack.withLock { $0 = true } }
        })
        defer { stream.stop() }
        try await Task.sleep(for: .milliseconds(300))
        try shell("touch away/other; mv away/a a")
        for _ in 0..<300 where !isBack.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(100)) }
        #expect(isBack.withLock { $0 })
    }

    /// Another process edits the folder; events name the folders to look
    /// at, and a stream from a saved ID replays them.
    @Test func volumeEventsNameTheFolders() async throws {
        let f = try await Fixture(["a/1.flac", "b/2.flac"])
        let volume = try #require(DeviceVolume(containing: f.folder))
        let root = try #require(DeviceVolume.path(of: f.folder))
        guard volume.historyUUID != nil else { return }

        final class Seen: Sendable {
            let state = Mutex((dirty: DirtyFolders(), last: UInt64(0), done: false))
        }
        func watch(since: UInt64?) throws -> (VolumeEventStream, Seen) {
            let seen = Seen()
            let stream = try #require(VolumeEventStream(volume: volume, folders: [root], since: since, latency: 0.1) { batch in
                seen.state.withLock { state in
                    for event in batch.events { state.dirty.note(event, root: root) }
                    state.last = max(state.last, batch.lastEventID)
                    state.done = state.done || batch.historyDone
                }
            })
            return (stream, seen)
        }
        func shell(_ script: String) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", script]
            process.currentDirectoryURL = f.folder
            try process.run(); process.waitUntilExit()
        }
        func wait(_ seen: Seen, until: (DirtyFolders) -> Bool) async throws {
            for _ in 0..<100 where !seen.state.withLock({ until($0.dirty) }) { try await Task.sleep(for: .milliseconds(100)) }
        }
        let start = FSEventsGetCurrentEventId()
        let (live, seen) = try watch(since: nil)
        defer { live.stop() }
        try await Task.sleep(for: .milliseconds(300))
        try shell("mv a/1.flac a/one.flac; mv b c")
        try await wait(seen) { $0.folders.contains("a") && $0.trees.isSuperset(of: ["b", "c"]) }
        let dirty = seen.state.withLock { $0.dirty }
        #expect(dirty.folders.contains("a") && dirty.trees.isSuperset(of: ["b", "c"]) && !dirty.isAll)
        try await f.sync(dirty)
        #expect(try f.songs()["1"]?.path == "a/one.flac")
        #expect(try f.songs()["2"]?.path == "c/2.flac")

        let (replay, replayed) = try watch(since: start)
        defer { replay.stop() }
        try await wait(replayed) { $0.folders.contains("a") && $0.trees.contains("c") }
        #expect(replayed.state.withLock { $0.dirty.folders.contains("a") && $0.dirty.trees.contains("c") })
    }

    /// Several folders of one disk: each is heard live, and what happened in
    /// any of them meanwhile is replayed before the position moves on.
    @Test func everyFolderOfADiskIsWatched() async throws {
        let f = try await Fixture(["a/1.flac", "b/2.flac", "c/3.flac"])
        let volume = try #require(DeviceVolume(containing: f.folder))
        let root = try #require(DeviceVolume.path(of: f.folder))
        guard volume.historyUUID != nil else { return }
        let folders = ["a", "b", "c"].map { root + "/" + $0 }

        final class Seen: Sendable { let state = Mutex((paths: Set<String>(), early: UInt64(0), last: UInt64(0), done: 0)) }
        func watch(since: UInt64?) throws -> (VolumeEventStream, Seen) {
            let seen = Seen()
            let stream = try #require(VolumeEventStream(volume: volume, folders: folders, since: since, latency: 0.1) { batch in
                seen.state.withLock { state in
                    state.paths.formUnion(batch.events.map(\.path))
                    if batch.historyDone { state.done += 1 }
                    if since != nil, state.done == 0 { state.early = max(state.early, batch.lastEventID) }
                    state.last = max(state.last, batch.lastEventID)
                }
            })
            return (stream, seen)
        }
        func wait(_ seen: Seen, until: ((paths: Set<String>, early: UInt64, last: UInt64, done: Int)) -> Bool) async throws {
            for _ in 0..<100 where !seen.state.withLock({ until($0) }) { try await Task.sleep(for: .milliseconds(100)) }
        }
        let new = Set(folders.map { $0 + "/new.flac" })
        let start = FSEventsGetCurrentEventId()
        let (live, seen) = try watch(since: nil)
        defer { live.stop() }
        try await Task.sleep(for: .milliseconds(300))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "for d in a b c; do cp $d/*.flac $d/new.flac; done"]
        process.currentDirectoryURL = f.folder
        try process.run(); process.waitUntilExit()
        try await wait(seen) { $0.paths.isSuperset(of: new) }
        #expect(seen.state.withLock { $0.paths.isSuperset(of: new) && $0.last > start })

        let (replay, replayed) = try watch(since: start)
        defer { replay.stop() }
        try await wait(replayed) { $0.paths.isSuperset(of: new) && $0.done > 0 }
        let state = replayed.state.withLock { $0 }
        #expect(state.paths.isSuperset(of: new))
        #expect(state.done == 1 && state.early == 0 && state.last > start)
    }

    @Test func caseOnlyRenameIsMovedNotHardLink() async throws {
        let stat = ImportFileStat(volumeUUID: "VOL-1", fileID: 42, size: 1000, mtimeNs: 100)
        let old = KnownLocation(id: "loc-1", assetID: "asset-1", sourceID: "src-1", path: "a/song.flac", stat: stat, format: "flac", durationMs: 1000)
        let renamed = ScannedFile(url: URL(fileURLWithPath: "/Music/a/Song.flac"), sourceID: "src-1", relativePath: "a/Song.flac",
                                  volumeUUID: "VOL-1", fileID: 42, size: 1000, mtimeNs: 100)
        let env = SyncEnvironment(
            byFile: { vol, id in vol == "VOL-1" && id == 42 ? old : nil },
            locate: { _ in nil },
            isInPlace: { _ in true }, // simulates case-insensitive stat("a/song.flac") succeeding
            missing: { _ in [] },
            probe: { _ in ("flac", 1000) })

        let moved = try await SyncClassifier.classify(listing: [renamed], known: [old], environment: env)
        #expect(moved == [.moved(old, to: renamed, contentChanged: false)])

        let exact = ScannedFile(url: URL(fileURLWithPath: "/Music/a/song.flac"), sourceID: "src-1", relativePath: "a/song.flac",
                                volumeUUID: "VOL-1", fileID: 42, size: 1000, mtimeNs: 100)
        let hardLink = try await SyncClassifier.classify(listing: [exact, renamed], known: [old], environment: env)
        #expect(hardLink.isEmpty)
    }

    @Test func secondaryLocationUpdateCommitsAndUpdatesSearchSeq() async throws {
        let f = try await Fixture(["1.flac"])
        let song = try #require(try f.songs()["1"])
        let sourceID = f.source
        let asset: String = try #require(try await f.store.pool.read { db in
            try String.fetchOne(db, sql: "SELECT media_asset_id FROM track WHERE id = ?", arguments: [song.id])
        })
        let primary: String = try #require(try await f.store.pool.read { db in
            try String.fetchOne(db, sql: "SELECT id FROM media_location WHERE media_asset_id = ? AND is_primary = 1", arguments: [asset])
        })
        let secondaryStat = ImportFileStat(volumeUUID: "V2", fileID: 999, size: 100_000, mtimeNs: 123)
        try await f.store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO media_location (id, media_asset_id, kind, source_id, relative_path, last_known_path, is_primary, availability, volume_uuid, file_id, size, mtime_ns)
                VALUES ('loc-2', ?, 'referenced', ?, 'copy.flac', '/tmp/copy.flac', 0, 'available', 'V2', 999, 100000, 123)
                """, arguments: [asset, sourceID])
        }
        let secondary = KnownLocation(id: "loc-2", assetID: asset, sourceID: sourceID, path: "copy.flac", stat: secondaryStat, availability: "available", durationMs: 1000)
        var plan = SyncPlan()
        plan.changes = [.missing(secondary, pathTaken: false)]
        let batch = try await f.store.applySync(plan)
        #expect(batch != nil)
        #expect(try await f.store.pool.read { db in try String.fetchOne(db, sql: "SELECT availability FROM media_location WHERE id = 'loc-2'") } == "missing")
        #expect(try await f.store.pool.read { db in try String.fetchOne(db, sql: "SELECT availability FROM track WHERE id = ?", arguments: [song.id]) } == "available")

        let seqAfterFirst = try f.store.changeSeq()
        #expect(try await f.store.applySync(plan) == nil)
        #expect(try f.store.changeSeq() == seqAfterFirst)

        let searchBefore: Int64 = try #require(try await f.store.pool.read { db in
            try Int64.fetchOne(db, sql: "SELECT search_seq FROM track WHERE id = ?", arguments: [song.id])
        })
        let primaryStat: ImportFileStat = try #require(try await f.store.pool.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT volume_uuid, file_id, size, mtime_ns FROM media_location WHERE id = ?", arguments: [primary]) else { return nil }
            return ImportFileStat(volumeUUID: row["volume_uuid"], fileID: row["file_id"], size: row["size"], mtimeNs: row["mtime_ns"])
        })
        let primaryLoc = KnownLocation(id: primary, assetID: asset, sourceID: sourceID, path: "1.flac", stat: primaryStat, availability: "available", durationMs: 1000)
        var takenPlan = SyncPlan()
        takenPlan.changes = [.missing(primaryLoc, pathTaken: true)]
        #expect(try await f.store.applySync(takenPlan) != nil)
        let searchAfter: Int64 = try #require(try await f.store.pool.read { db in
            try Int64.fetchOne(db, sql: "SELECT search_seq FROM track WHERE id = ?", arguments: [song.id])
        })
        #expect(searchAfter > searchBefore)
    }
}
