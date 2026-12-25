import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// design §9.5, §10.5, §12.3: import commits, recognising known files,
/// programs, playlists, sources and the ways songs leave the library.
@Suite struct ImportTests {
    final class Library: @unchecked Sendable {
        let store: LibraryStore
        let root: URL
        let music: URL

        init(mode: String = "referenced") throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("import-\(UUID().uuidString)").resolvingSymlinksInPath()
            music = root.appendingPathComponent("Music")
            try FileManager.default.createDirectory(at: music, withIntermediateDirectories: true)
            store = try LibraryStore.create(at: root.appendingPathComponent("Lib"), name: "L", mode: mode)
        }
        deinit { try? FileManager.default.removeItem(at: root) }

        @discardableResult
        func file(_ path: String, _ text: String? = nil) throws -> URL {
            let url = music.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data((text ?? path).utf8).write(to: url)
            return url
        }

        func source(_ path: String = "") async throws -> String {
            let url = path.isEmpty ? music : music.appendingPathComponent(path)
            return try await store.addSource(SourceInput(kind: .directory, displayName: "S", bookmark: nil, path: url.path))
        }

        func scan(_ source: String, path: String = "", manual: Bool = false, playlist: String? = nil, bound: Bool = false,
                  preparer: some ImportPreparer = TestPreparer()) async throws -> ImportSummary {
            try await store.importFiles(
                from: DirectoryBatchSequence(roots: [ImportRoot(url: path.isEmpty ? music : music.appendingPathComponent(path), sourceID: source)]),
                to: ImportDestination(playlistID: playlist, boundFolders: bound ? [.init(sourceID: source)] : [], isManual: manual), preparer: preparer)
        }

        func pick(_ urls: [URL], playlist: String? = nil, preparer: some ImportPreparer = TestPreparer()) async throws -> ImportSummary {
            try await store.importFiles(from: DirectoryBatchSequence(roots: urls.map { ImportRoot(url: $0) }),
                                        to: ImportDestination(playlistID: playlist, isManual: true), preparer: preparer)
        }

        func value<T: DatabaseValueConvertible>(_ sql: String, _ arguments: StatementArguments = []) throws -> T? {
            try store.pool.read { db in try T.fetchOne(db, sql: sql, arguments: arguments) }
        }
        func count(_ sql: String, _ arguments: StatementArguments = []) throws -> Int { try value(sql, arguments) ?? 0 }
        func strings(_ sql: String, _ arguments: StatementArguments = []) throws -> [String] {
            try store.pool.read { db in try String.fetchAll(db, sql: sql, arguments: arguments) }
        }
        func titles(in playlist: String) throws -> [String] {
            try strings("SELECT t.title FROM playlist_entry e JOIN track t ON t.id = e.track_id WHERE e.playlist_id = ? ORDER BY e.position", [playlist])
        }
    }

    /// The file's name is its title; `x|3` in the name splits it in three.
    struct TestPreparer: ImportPreparer {
        var managed = false
        var segments = 0
        var replacing = false
        var contentMatch = false
        var fails: @Sendable (URL) -> Bool = { _ in false }
        var duringPrepare: @Sendable () -> Void = {}

        func prepare(_ request: ImportRequest, in store: LibraryStore) async throws -> PreparedImport {
            duringPrepare()
            let file = request.file
            if fails(file.url) { throw CommandError.invalid("broken") }
            let location = ImportedLocation(sourceID: file.sourceID, relativePath: file.sourceID == nil ? nil : file.relativePath,
                                            bookmark: nil, path: file.url.path, stat: file.stat)
            var match = request.match
            if match == nil, contentMatch { match = try store.importContentMatch(file.url, size: file.size, before: request.startedAt) }
            if let match, !replacing {
                return .reuse(ImportReuse(assetID: match.assetID, trackIDs: match.trackIDs, location: managed ? nil : location))
            }
            let title = file.url.deletingPathExtension().lastPathComponent
            let embedded = ValueSource.embedded(at: request.startedAt)
            func track(_ index: Int?) -> ImportedTrack {
                ImportedTrack(segment: index.map { ImportedSegment(index: $0, start: Int64($0 * 100), length: 100, timescale: 75) }, durationMs: 1000,
                              values: [ImportedValue(.title, .text(index.map { "\(title) \($0)" } ?? title), embedded),
                                       ImportedValue(.artist, .text("Artist"), embedded), ImportedValue(.album, .text("Album"), embedded)])
            }
            let tracks = segments == 0 ? [track(nil)] : (1...segments).map(track)
            let placement: ImportedPlacement = if replacing, let match { .existing(assetID: match.assetID) }
                else if managed { .managed(try store.placeManagedMedia(file.url)) } else { .referenced(location, companions: []) }
            var media = ImportedMedia(placement: placement, originalFileName: file.url.lastPathComponent, audio: ImportedAudio(format: "flac"), tracks: tracks,
                                      origin: managed ? (file.url.path, file.stat) : nil)
            media.replaces = replacing ? match?.trackIDs ?? [] : []
            return .media(media)
        }
    }

    // MARK: Importing

    @Test func inPlaceImportThenRescan() async throws {
        let lib = try Library()
        try lib.file("a/one.flac"); try lib.file("a/two.flac"); try lib.file("notes.txt")
        let source = try await lib.source()
        let first = try await lib.scan(source)
        #expect(first.imported == 2 && first.newTracks == 2 && first.failed == 0)
        #expect(try lib.strings("SELECT relative_path FROM media_location ORDER BY relative_path") == ["a/one.flac", "a/two.flac"])
        #expect(try lib.count("SELECT count(*) FROM track WHERE album_id IS NOT NULL AND title_sort != x''") == 2)
        #expect(try lib.count("SELECT count(*) FROM album") == 1)
        #expect(try lib.count("SELECT count(*) FROM track_artist") == 2)
        let seq = try lib.store.changeSeq()
        let again = try await lib.scan(source)
        #expect(again.duplicates == 2 && again.imported == 0)
        #expect(try lib.store.changeSeq() == seq)
        #expect(try lib.count("SELECT count(*) FROM background_job WHERE kind = 'import' AND state = 'succeeded'") == 2)
        #expect(try lib.count("SELECT count(*) FROM background_job_item WHERE error = 'duplicate' AND track_id IS NOT NULL") == 2)
    }

    @Test func newTracksArePublishedAsInserted() async throws {
        let lib = try Library()
        try lib.file("one.flac")
        let source = try await lib.source()
        let track = ImportedTrack(durationMs: 1, values: [ImportedValue(.title, .text("T"), .embedded(at: 1))], credits: ["A & B, C", "D"])
        let place = ImportedLocation(sourceID: source, relativePath: "one.flac", bookmark: nil, path: "/x", stat: ImportFileStat(volumeUUID: "V", fileID: 1, size: 1, mtimeNs: 1))
        let media = ImportedMedia(placement: .referenced(place, companions: []), originalFileName: "one.flac", audio: ImportedAudio(), tracks: [track])
        let file = try #require(ScannedFile(url: lib.music.appendingPathComponent("one.flac"), sourceID: source, relativePath: "one.flac"))
        try await lib.store.pool.write { db in try db.execute(sql: "INSERT INTO background_job (id, kind, state, created_at) VALUES ('J', 'import', 'running', 0)") }
        let events = lib.store.changes.subscribe()
        let outcome = await lib.store.commitImport([ImportCommitItem(file: file, result: .media(media))], to: ImportDestination(isManual: true), jobID: "J", firstSeq: 0)
        #expect(outcome.newTracks == [track.id])
        while let event = await events.next() {
            guard case .batch(let batch) = event else { continue }
            #expect(batch.tracksInserted == [track.id] && batch.tracksUpdated.isEmpty)
            break
        }
        // Names given one by one are not split.
        #expect(try lib.strings("SELECT credited_name FROM track_artist WHERE track_id = ? ORDER BY position", [track.id]) == ["A & B, C", "D"])
    }

    @Test func movedFileKeepsItsTrack() async throws {
        let lib = try Library()
        let url = try lib.file("a/one.flac")
        let source = try await lib.source()
        _ = try await lib.scan(source)
        let id: String? = try lib.value("SELECT id FROM track")
        try FileManager.default.createDirectory(at: lib.music.appendingPathComponent("b"), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: url, to: lib.music.appendingPathComponent("b/renamed.flac"))
        #expect(try await lib.scan(source).duplicates == 1)
        #expect(try lib.strings("SELECT id FROM track") == [id])
        #expect(try lib.strings("SELECT relative_path FROM media_location") == ["b/renamed.flac"])
    }

    @Test func identicalCopyBecomesAnotherLocation() async throws {
        let lib = try Library()
        try lib.file("a/one.flac", "same bytes")
        let source = try await lib.source()
        _ = try await lib.scan(source)
        try await Task.sleep(for: .milliseconds(5))
        try lib.file("b/copy.flac", "same bytes")
        #expect(try await lib.scan(source, preparer: TestPreparer(contentMatch: true)).duplicates == 2)
        #expect(try lib.count("SELECT count(*) FROM track") == 1)
        #expect(try lib.count("SELECT count(*) FROM media_location") == 2)
        #expect(try lib.count("SELECT count(*) FROM media_location WHERE is_primary = 1") == 1)
    }

    @Test func managedImportCopiesAndKnowsTheOriginal() async throws {
        let lib = try Library(mode: "managed")
        let url = try lib.file("one.flac", "audio")
        let preparer = TestPreparer(managed: true)
        #expect(try await lib.pick([url], preparer: preparer).imported == 1)
        let path = try #require(try lib.value("SELECT managed_path FROM media_location") as String?)
        #expect(try String(contentsOf: lib.store.media.url(path), encoding: .utf8) == "audio")
        #expect(try lib.count("SELECT count(*) FROM pending_file_operation") == 0)
        #expect(try await lib.pick([url], preparer: preparer).duplicates == 1)
        #expect(try lib.count("SELECT count(*) FROM track") == 1)
    }

    @Test func oneBadFileCostsOnlyItself() async throws {
        let lib = try Library()
        for name in ["a", "bad", "c"] { try lib.file("\(name).flac") }
        let source = try await lib.source()
        let summary = try await lib.scan(source, preparer: TestPreparer(fails: { $0.lastPathComponent == "bad.flac" }))
        #expect(summary.imported == 2 && summary.failed == 1)
        #expect(summary.failures.map(\.url.lastPathComponent) == ["bad.flac"])
        #expect(try lib.strings("SELECT input FROM background_job_item WHERE state = 'failed'").map { ($0 as NSString).lastPathComponent } == ["bad.flac"])
    }

    @Test func refusedRowUndoesItsManagedCopy() async throws {
        let lib = try Library(mode: "managed")
        let good = try lib.file("good.flac"), bad = try lib.file("bad.flac")
        struct Refused: ImportPreparer {
            func prepare(_ request: ImportRequest, in store: LibraryStore) async throws -> PreparedImport {
                guard case .media(var media) = try await TestPreparer(managed: true).prepare(request, in: store) else { return .failed("") }
                // A user value that cannot be automatic: the commit refuses it.
                if request.file.url.lastPathComponent == "bad.flac" {
                    media.tracks[0].values.append(ImportedValue(.genreTags, .text("x"), ValueSource(origin: .user, userSelected: false, recordedAt: 1)))
                }
                return .media(media)
            }
        }
        let summary = try await lib.pick([good, bad], preparer: Refused())
        #expect(summary.imported == 1 && summary.failed == 1)
        #expect(try lib.strings("SELECT title FROM track") == ["good"])
        let files = FileManager.default.enumerator(at: lib.store.rootURL.appendingPathComponent("Media"), includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "flac" }.count
        #expect(files == 1)
        #expect(try lib.count("SELECT count(*) FROM pending_file_operation") == 0)
    }

    @Test func cancellingKeepsCommittedBatchesOnly() async throws {
        let lib = try Library(mode: "managed")
        var urls: [URL] = []
        for index in 0..<30 { urls.append(try lib.file("\(index).flac")) }
        let counter = Counter(), store = lib.store, roots = urls.map { ImportRoot(url: $0) }
        let task = Task {
            try await store.importFiles(from: DirectoryBatchSequence(roots: roots, batchSize: 5), to: ImportDestination(isManual: true),
                                        preparer: TestPreparer(managed: true, duringPrepare: {
                                            counter.increment()
                                            if counter.value == 12 { withUnsafeCurrentTask { $0?.cancel() } }
                                            Thread.sleep(forTimeInterval: 0.005)
                                        }), onBatchCommitted: { _ in })
        }
        while counter.value < 12 { try await Task.sleep(for: .milliseconds(2)) }
        task.cancel()
        let summary = try await task.value
        #expect(summary.wasCancelled && summary.newTracks < 30)
        #expect(try lib.count("SELECT count(*) FROM track") == summary.newTracks)
        let files = FileManager.default.enumerator(at: lib.store.rootURL.appendingPathComponent("Media"), includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "flac" }.count
        #expect(files == summary.newTracks)
        #expect(try lib.count("SELECT count(*) FROM pending_file_operation") == 0)
        #expect(try lib.value("SELECT state FROM background_job") == "cancelled")
    }

    // MARK: Programs

    @Test func splittingAWholeFileHandsOverItsPlaylists() async throws {
        let lib = try Library()
        try lib.file("a.flac"); try lib.file("disc.flac"); try lib.file("z.flac")
        let source = try await lib.source()
        _ = try await lib.scan(source)
        let ids = try lib.strings("SELECT id FROM track ORDER BY title")
        let playlist = try await lib.store.createPlaylist(name: "P", trackIDs: ids)
        let disc = lib.music.appendingPathComponent("disc.flac")
        _ = try await lib.pick([disc], preparer: TestPreparer(segments: 3, replacing: true))
        #expect(try lib.titles(in: playlist) == ["a", "disc 1", "disc 2", "disc 3", "z"])
        #expect(try lib.strings("SELECT kind FROM media_asset WHERE original_file_name = 'disc.flac'") == ["program"])
        #expect(try lib.count("SELECT count(*) FROM track WHERE id = ?", [ids[1]]) == 0)
        #expect(try lib.count("SELECT count(*) FROM ignore_rule") == 0)

        // New bounds: segments that stay keep their track.
        let before = try lib.strings("SELECT id FROM track WHERE segment_index IN (1, 2) ORDER BY segment_index")
        _ = try await lib.pick([disc], preparer: TestPreparer(segments: 2, replacing: true))
        #expect(try lib.strings("SELECT id FROM track WHERE segment_index IS NOT NULL ORDER BY segment_index") == before)
        #expect(try lib.titles(in: playlist) == ["a", "disc 1", "disc 2", "z"])
        #expect(try lib.count("SELECT count(*) FROM track_segment_state") == 0)
    }

    // MARK: Playlists and sources

    @Test func importIntoPlaylistBindsChosenSourcesOnly() async throws {
        let lib = try Library()
        try lib.file("in/a.flac"); try lib.file("in/b.flac")
        let single = try lib.file("out/c.flac")
        let source = try await lib.source("in")
        let playlist = try await lib.store.createPlaylist(name: "P")
        let summary = try await lib.scan(source, path: "in", manual: true, playlist: playlist, bound: true)
        #expect(summary.playlistAdditions == 2)
        #expect(try lib.count("SELECT count(*) FROM playlist_entry WHERE manual = 0") == 2)
        _ = try await lib.pick([single], playlist: playlist)
        #expect(try lib.titles(in: playlist) == ["a", "b", "c"])
        #expect(try lib.count("SELECT count(*) FROM playlist_entry WHERE manual = 1") == 1)

        // Removed by hand: a scan leaves it out, choosing it again brings it back.
        let a: String = try #require(try lib.value("SELECT id FROM track WHERE title = 'a'"))
        _ = try await lib.store.removeFromPlaylist(playlist, trackIDs: [a])
        try lib.file("in/d.flac")
        _ = try await lib.scan(source, path: "in")
        #expect(try lib.titles(in: playlist) == ["b", "c", "d"])
        #expect(try await lib.scan(source, path: "in", manual: true, playlist: playlist, bound: true).playlistAdditions == 1)
        #expect(try lib.titles(in: playlist) == ["b", "c", "d", "a"])

        // No longer followed: only what the source brought leaves.
        let binding: String = try #require(try lib.value("SELECT id FROM playlist_source_binding"))
        #expect(try await lib.store.unbindPlaylist(binding) == 3)
        #expect(try lib.titles(in: playlist) == ["c"])
        #expect(try lib.count("SELECT count(*) FROM track") == 4)
    }

    /// Files picked inside a followed or unfollowed folder are the user's
    /// own additions: the folder is not put on the playlist, and they stay
    /// when the playlist stops following it.
    @Test func filesPickedInsideASourceNeverBindIt() async throws {
        let lib = try Library()
        for name in ["in/a", "in/b", "out/c"] { try lib.file("\(name).flac") }
        let source = try await lib.source()
        _ = try await lib.scan(source)
        let playlist = try await lib.store.createPlaylist(name: "P")
        let a = lib.music.appendingPathComponent("in/a.flac")
        #expect(try await lib.pick([a], playlist: playlist).playlistAdditions == 1)
        #expect(try lib.count("SELECT count(*) FROM playlist_source_binding") == 0)
        try lib.file("in/d.flac")
        _ = try await lib.scan(source)
        #expect(try lib.titles(in: playlist) == ["a"])

        #expect(try lib.store.tracksJoining(playlist: playlist, source: source, folder: "in") == 2)
        let binding = try await lib.store.bindPlaylist(playlist, toSource: source, folder: "in")
        #expect(try lib.titles(in: playlist) == ["a", "b", "d"])
        #expect(try lib.store.tracksJoining(playlist: playlist, source: source) == 1)
        let e = try lib.file("in/e.flac")
        #expect(try await lib.pick([lib.music.appendingPathComponent("in/b.flac"), e], playlist: playlist).playlistAdditions == 1)
        #expect(try lib.store.tracksOnlyHeld(byBinding: binding) == 1)
        #expect(try await lib.store.unbindPlaylist(binding) == 1)
        #expect(try lib.titles(in: playlist) == ["a", "b", "e"])
    }

    @Test func unbindingCanKeepTheSongs() async throws {
        let lib = try Library()
        for name in ["a", "b"] { try lib.file("\(name).flac") }
        let source = try await lib.source()
        _ = try await lib.scan(source)
        let playlist = try await lib.store.createPlaylist(name: "P")
        let binding = try await lib.store.bindPlaylist(playlist, toSource: source)
        #expect(try await lib.store.unbindPlaylist(binding, keepingTracks: true) == 0)
        #expect(try lib.titles(in: playlist) == ["a", "b"])
        #expect(try lib.count("SELECT count(*) FROM playlist_entry WHERE manual = 0") == 0)
        try lib.file("c.flac")
        _ = try await lib.scan(source)
        #expect(try lib.titles(in: playlist) == ["a", "b"])
    }

    @Test func missingPlaylistStopsTheImportFirst() async throws {
        let lib = try Library()
        let url = try lib.file("a.flac")
        await #expect(throws: CommandError.notFound("gone")) { _ = try await lib.pick([url], playlist: "gone") }
        #expect(try lib.count("SELECT count(*) FROM track") == 0)
    }

    @Test func removingASourceKeepsWhatTheUserPlacedElsewhere() async throws {
        let lib = try Library()
        for name in ["a", "b", "c"] { try lib.file("\(name).flac") }
        let source = try await lib.source()
        _ = try await lib.scan(source)
        let kept: String = try #require(try lib.value("SELECT id FROM track WHERE title = 'b'"))
        _ = try await lib.store.createPlaylist(name: "P", trackIDs: [kept])
        #expect(try lib.store.tracksOnlyInSource(source) == 2)
        _ = try await lib.store.removeSource(source)
        #expect(try lib.strings("SELECT id FROM track") == [kept])
        #expect(try lib.value("SELECT availability FROM track") == "missing")
        #expect(try lib.count("SELECT count(*) FROM ignore_rule") == 0)
        // Added again: everything is back, and the kept song plays.
        let again = try await lib.source()
        let summary = try await lib.scan(again)
        #expect(summary.imported == 2 && summary.duplicates == 1)
        #expect(try lib.value("SELECT availability FROM track WHERE id = ?", [kept]) == "available")
        #expect(try lib.value("SELECT l.source_id FROM track t JOIN media_location l ON l.media_asset_id = t.media_asset_id WHERE t.id = ?", [kept]) == again)
    }

    @Test func excludedFolderKeepsItsSongsUntilItReturns() async throws {
        let lib = try Library()
        for name in ["a", "skip/b", "skipped/c"] { try lib.file("\(name).flac") }
        let source = try await lib.source()
        _ = try await lib.scan(source)
        _ = try await lib.store.setExcludedPaths(source, ["skip"])
        #expect(try lib.strings("SELECT title FROM track WHERE availability = 'missing'") == ["b"])
        _ = try await lib.store.setExcludedPaths(source, [])
        let summary = try await lib.scan(source)
        #expect(summary.imported == 0)
        #expect(try lib.count("SELECT count(*) FROM track WHERE availability = 'available'") == 3)
    }

    @Test func overlappingSourcesMerge() async throws {
        let lib = try Library()
        try lib.file("in/x/a.flac")
        let inner = try await lib.source("in")
        _ = try await lib.scan(inner, path: "in")
        _ = try await lib.store.setExcludedPaths(inner, ["skip"])
        let playlist = try await lib.store.createPlaylist(name: "P")
        _ = try await lib.store.bindPlaylist(playlist, toSource: inner)
        #expect(try lib.store.sourceOverlap(path: lib.music.appendingPathComponent("in/x").path) == .inside(inner))
        #expect(try lib.store.sourceOverlap(path: lib.music.path) == .contains([inner]))
        #expect(try lib.store.sourceOverlap(path: lib.music.path + "/inner") == .none)
        let outer = try await lib.source()
        _ = try await lib.store.mergeSources([inner], into: outer)
        #expect(try lib.strings("SELECT relative_path FROM media_location WHERE source_id = ?", [outer]) == ["in/x/a.flac"])
        #expect(try lib.store.excludedPaths(outer) == ["in/skip"])
        #expect(try lib.strings("SELECT relative_path FROM playlist_source_binding") == ["in"])
        #expect(try lib.titles(in: playlist) == ["a"])
        try lib.file("other.flac"); try lib.file("in/new.flac")
        _ = try await lib.scan(outer)
        #expect(try lib.titles(in: playlist) == ["a", "new"])
    }

    // MARK: Removing

    @Test func removedFileStaysOutUntilChosenAgain() async throws {
        let lib = try Library()
        let url = try lib.file("a.flac")
        let source = try await lib.source()
        _ = try await lib.scan(source)
        _ = try await lib.store.removeTracks(try lib.strings("SELECT id FROM track"))
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(try await lib.scan(source).skipped == 1)
        #expect(try lib.count("SELECT count(*) FROM track") == 0)
        #expect(try await lib.pick([url]).imported == 1)
        #expect(try lib.count("SELECT count(*) FROM ignore_rule") == 0)
    }

    @Test func removingIgnoresTheFilesTheAudioCameFrom() async throws {
        let lib = try Library()
        let audio = try lib.file("a.m4a"), movie = try lib.file("a.mp4"), ncm = try lib.file("a.ncm")
        let stats = try [audio, movie, ncm].map { try #require(ImportFileStat.of($0)) }
        var archive = withUnsafeBytes(of: stats[1].fileID.littleEndian) { Data($0) }
        archive.append(Data(count: 8))
        let video: [String: Any] = ["path": movie.path, "fingerprint": ["fileSize": 1, "modifiedAt": 0, "identity":
            ["volumeUUID": stats[1].volumeUUID ?? "", "resourceIdentifierArchive": archive.base64EncodedString()]]]
        let place = ImportedLocation(sourceID: nil, relativePath: nil, bookmark: nil, path: audio.path, stat: stats[0],
                                     videoSource: String(decoding: try JSONSerialization.data(withJSONObject: video), as: UTF8.self))
        struct Fixed: ImportPreparer {
            let place: ImportedLocation, ncm: URL, stat: ImportFileStat
            func prepare(_ request: ImportRequest, in store: LibraryStore) async throws -> PreparedImport {
                if let match = request.match { return .reuse(ImportReuse(assetID: match.assetID, trackIDs: match.trackIDs)) }
                return .media(ImportedMedia(placement: .referenced(place, companions: []), originalFileName: "a.m4a", audio: ImportedAudio(),
                                            tracks: [ImportedTrack(durationMs: 1, values: [])],
                                            conversion: ImportedConversion(sourcePath: ncm.path, sourceStat: stat)))
            }
        }
        let preparer = Fixed(place: place, ncm: ncm, stat: stats[2])
        #expect(try await lib.pick([audio], preparer: preparer).imported == 1)
        let sequence = { (url: URL) in DirectoryBatchSequence(roots: [ImportRoot(url: url)], extensions: ["mp4", "ncm", "m4a"]) }
        for url in [movie, ncm] {
            // The originals are known through the track they became.
            #expect(try await lib.store.importFiles(from: sequence(url), to: ImportDestination(isManual: true), preparer: preparer).duplicates == 1)
        }
        _ = try await lib.store.removeTracks(try lib.strings("SELECT id FROM track"), trash: [:])
        #expect(try lib.count("SELECT count(*) FROM ignore_rule") == 3)
        for url in [audio, movie, ncm] {
            #expect(try await lib.store.importFiles(from: sequence(url), to: ImportDestination(isManual: false), preparer: preparer).skipped == 1)
        }
    }

    @Test func trashIsQueuedWithTheRemoval() async throws {
        let lib = try Library()
        let url = try lib.file("a.flac")
        _ = try await lib.pick([url])
        let id: String = try #require(try lib.value("SELECT id FROM track")), asset: String = try #require(try lib.value("SELECT id FROM media_asset"))
        #expect(try lib.store.tracksSharingMedia(with: [id]) == [asset: [id]])
        _ = try await lib.store.removeTracks([id], trash: [asset: url])
        #expect(try lib.strings("SELECT kind FROM pending_file_operation") == ["trash_user_file"])
        // Replaced meanwhile: another file, which nobody confirmed.
        try FileManager.default.removeItem(at: url)
        try lib.file("a.flac", "something else")
        #expect(try lib.store.runFileOperations().conflicts.count == 1)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test func similarTracksCompareNamesAndLength() async throws {
        let lib = try Library()
        _ = try await lib.pick([try lib.file("Café.flac")])
        let later = LibraryStore.nowMs() + 1000
        #expect(try lib.store.similarTracks(title: "CAFE", artist: "artist", durationMs: 1400, toleranceMs: 500, before: later).count == 1)
        #expect(try lib.store.similarTracks(title: "CAFE", artist: "artist", durationMs: 1600, toleranceMs: 500, before: later).isEmpty)
        #expect(try lib.store.similarTracks(title: "Cafe", artist: "other", durationMs: 1000, toleranceMs: 500, before: later).isEmpty)
    }

    @Test func managedLibraryCreatesMediaDirectoryOnCreate() throws {
        let lib = try Library(mode: "managed")
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: lib.store.rootURL.appendingPathComponent("Media").path, isDirectory: &isDir))
        #expect(isDir.boolValue)
    }

    @Test func importOriginsOnlyIndexPathWhenIdentityIsMissing() {
        var origins = ImportOrigins()
        let withID = LJ(["volumeUUID": "VOL-1", "fileID": 100, "path": "/Music/old.flac"])
        origins.add("asset-1", json: withID)
        #expect(origins.byFile["VOL-1:100"] == "asset-1")
        #expect(origins.byPath["/Music/old.flac"] == nil)

        let withoutID = LJ(["path": "/Music/legacy.flac"])
        origins.add("asset-2", json: withoutID)
        #expect(origins.byPath["/Music/legacy.flac"] == "asset-2")
    }

    @Test func manualReuseForgetsIgnoreRuleEvenWhenBatchIsEmpty() async throws {
        let lib = try Library()
        let url = try lib.file("a.flac")
        let source = try await lib.source()
        _ = try await lib.scan(source)
        let stat = try #require(ImportFileStat.of(url))
        try await lib.store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO ignore_rule (id, volume_uuid, file_id, last_known_path, reason, created_at)
                VALUES ('rule-1', ?, ?, ?, 'removed', 0)
                """, arguments: [stat.volumeUUID, stat.fileID, url.path])
        }
        let seqBefore = try lib.store.changeSeq()
        _ = try await lib.scan(source, manual: true)
        #expect(try lib.count("SELECT count(*) FROM ignore_rule") == 0)
        #expect(try lib.store.changeSeq() == seqBefore)
    }

    @Test func existingSplitCommitsManagedCompanionAndOrphanFilesIncludesIt() async throws {
        let lib = try Library(mode: "managed")
        let audio = try lib.file("disc.flac", "audio")
        let cue = try lib.file("disc.cue", "FILE \"disc.flac\" WAVE")
        _ = try await lib.pick([audio], preparer: TestPreparer(managed: true))
        let asset: String = try #require(try lib.value("SELECT id FROM media_asset"))
        let trackID: String = try #require(try lib.value("SELECT id FROM track"))
        try lib.store.stageExistingCompanions(assetID: asset, companions: [("cue", cue)])
        let seg = ImportedTrack(segment: ImportedSegment(index: 1, start: 0, length: 100, timescale: 75), durationMs: 1000,
                                values: [ImportedValue(.title, .text("Part 1"), .embedded(at: 1))])
        var media = ImportedMedia(placement: .existing(assetID: asset), originalFileName: "disc.flac", audio: ImportedAudio(format: "flac"), tracks: [seg])
        media.replaces = [trackID]
        let file = try #require(ScannedFile(url: audio, relativePath: "disc.flac"))
        try await lib.store.pool.write { db in try db.execute(sql: "INSERT INTO background_job (id, kind, state, created_at) VALUES ('J-cue', 'import', 'running', 0)") }
        let outcome = await lib.store.commitImport([ImportCommitItem(file: file, result: .media(media))], to: ImportDestination(isManual: true), jobID: "J-cue", firstSeq: 0)
        #expect(outcome.newTracks.count == 1)
        let managedCue = try #require(try lib.value("SELECT managed_path FROM media_companion WHERE media_asset_id = ? AND role = 'cue'", [asset]) as String?)
        #expect(FileManager.default.fileExists(atPath: lib.store.media.url(managedCue).path))
        #expect(try lib.store.orphanFiles().isEmpty)
    }

    @Test func fileAreasResolveSymlinksOnCopy() throws {
        let lib = try Library(mode: "managed")
        let real = try lib.file("real.flac", "payload-bytes")
        let link = lib.root.appendingPathComponent("link.flac")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let placed = try lib.store.media.place(from: link, at: "aa/song.flac")
        #expect(placed.bytes == Int64("payload-bytes".utf8.count))
        let mediaAttrs = try FileManager.default.attributesOfItem(atPath: lib.store.media.url("aa/song.flac").path)
        #expect(mediaAttrs[.type] as? FileAttributeType == .typeRegular)
        let stored = try lib.store.artwork.storeFile(at: link, ext: "jpg")
        let artAttrs = try FileManager.default.attributesOfItem(atPath: lib.store.artwork.url(hash: stored.hash, ext: "jpg").path)
        #expect(artAttrs[.type] as? FileAttributeType == .typeRegular)
    }
}
