import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// design §9.5, §10: chosen files brought into a folder source before their
/// rows, and taken back when the rows do not follow.
@Suite struct FilingTests {
    typealias Library = ImportTests.Library

    struct FilingPreparer: ImportPreparer {
        var folder: FilingFolder
        var isMove = false
        var inner = ImportTests.TestPreparer()

        func file(_ request: ImportRequest, in store: LibraryStore) async throws -> ImportFiling {
            guard request.file.sourceID == nil else { return .inPlace }
            var request = request
            let subject = try request.match.flatMap { try store.filingSubject($0, at: request.file) }
            if let match = request.match, subject == nil { return .done(.reuse(ImportReuse(assetID: match.assetID, trackIDs: match.trackIDs)), nil) }
            var filed = try store.placeFiled([FilingGroup(folder: "", files: [request.file.url])], in: folder, isMove: isMove, song: subject?.match.assetID)
            let placed = filed.scanned(filed.files[0])
            if let subject {
                filed.song = FiledSong(locationID: subject.locationID, trackIDs: subject.match.trackIDs,
                                       place: ImportedLocation(sourceID: placed.sourceID, relativePath: placed.relativePath, bookmark: nil,
                                                               path: placed.url.path, stat: placed.stat))
            }
            request.file = placed
            return .filed(request: request, filed)
        }

        func prepare(_ request: ImportRequest, in store: LibraryStore) async throws -> PreparedImport { try await inner.prepare(request, in: store) }
    }

    private func setup() async throws -> (Library, FilingFolder) {
        let lib = try Library()
        try FileManager.default.createDirectory(at: lib.music.appendingPathComponent("Songs"), withIntermediateDirectories: true)
        return (lib, FilingFolder(sourceID: try await lib.source("Songs"), root: lib.music.appendingPathComponent("Songs")))
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
    private func text(_ url: URL) throws -> String { String(decoding: try Data(contentsOf: url), as: UTF8.self) }
    private func operations(_ lib: Library) throws -> Int { try lib.count("SELECT count(*) FROM pending_file_operation") }
    private func hidden(_ folder: FilingFolder) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.root.path).filter { $0.hasPrefix(".") }
    }

    @Test(arguments: [false, true]) func aNewFileIsImportedFromTheFolder(isMove: Bool) async throws {
        let (lib, folder) = try await setup()
        let file = try lib.file("Downloads/a.flac")
        let summary = try await lib.pick([file], preparer: FilingPreparer(folder: folder, isMove: isMove))
        #expect(summary.newTracks == 1 && summary.failed == 0 && summary.filedTracks == 0 && summary.keptOriginals == 0)
        #expect(try lib.strings("SELECT source_id || ':' || relative_path FROM media_location") == ["\(folder.sourceID):a.flac"])
        #expect(exists(folder.root.appendingPathComponent("a.flac")) && exists(file) == !isMove)
        #expect(try operations(lib) == 0 && hidden(folder).isEmpty)
    }

    @Test(arguments: [false, true]) func aKnownSongKeepsItsIdentity(isMove: Bool) async throws {
        let (lib, folder) = try await setup()
        let file = try lib.file("Downloads/a.flac")
        _ = try await lib.pick([file])
        let track: String? = try lib.value("SELECT id FROM track")
        let summary = try await lib.pick([file], preparer: FilingPreparer(folder: folder, isMove: isMove))
        #expect(summary.newTracks == 0 && summary.filedTracks == 1)
        #expect(try lib.value("SELECT id FROM track") == track)
        #expect(try lib.strings("SELECT source_id || ':' || relative_path FROM media_location") == ["\(folder.sourceID):a.flac"])
        #expect(try lib.strings("SELECT last_known_path FROM media_location") == [folder.root.appendingPathComponent("a.flac").path])
        #expect(try lib.count("SELECT count(*) FROM track") == 1)
        #expect(exists(file) == !isMove)
        // In the folder now: nothing is left to file.
        #expect(try lib.store.filingSubjects(tracks: [track ?? ""]).isEmpty)
        #expect(try !lib.store.hasFilingSubjects(tracks: [track ?? ""]))
    }

    @Test func aTakenNameGetsANumberAndEqualFilesAreNotDoubled() async throws {
        let (lib, folder) = try await setup()
        let there = try lib.file("Songs/a.flac", "other")
        let file = try lib.file("Downloads/a.flac", "mine"), lyrics = try lib.file("Downloads/a.lrc", "words")
        let filed = try lib.store.placeFiled([FilingGroup(folder: "", files: [file, lyrics])], in: folder, isMove: false)
        #expect(filed.files.map(\.relativePath) == ["a 2.flac", "a 2.lrc"])
        #expect(try text(there) == "other")
        let again = try lib.store.placeFiled([FilingGroup(folder: "", files: [file, lyrics])], in: folder, isMove: false)
        #expect(again.files.map(\.relativePath) == ["a 2.flac", "a 2.lrc"] && again.files.allSatisfy(\.wasThere))
        #expect(throws: FilingError.nameTaken("a.flac")) {
            try lib.store.placeFiled([FilingGroup(folder: "", files: [file], keepsNames: true)], in: folder, isMove: false)
        }
    }

    @Test(arguments: [false, true]) func aFileThatIsNotImportedGoesBack(isMove: Bool) async throws {
        let (lib, folder) = try await setup()
        let file = try lib.file("Downloads/a.flac")
        var preparer = FilingPreparer(folder: folder, isMove: isMove)
        preparer.inner.fails = { _ in true }
        let summary = try await lib.pick([file], preparer: preparer)
        #expect(summary.failed == 1 && exists(file))
        #expect(!exists(folder.root.appendingPathComponent("a.flac")))
        #expect(try operations(lib) == 0)
    }

    @Test(arguments: [false, true]) func openingTakesBackWhatACrashLeft(isMove: Bool) async throws {
        let (lib, folder) = try await setup()
        let file = try lib.file("Downloads/a.flac")
        let filed = try lib.store.placeFiled([FilingGroup(folder: "New", files: [file])], in: folder, isMove: isMove)
        #expect(try operations(lib) == 1 && exists(filed.files[0].url))
        let result = try lib.store.compensateFileOperations()
        #expect(result.failed == [filed.operationID])
        #expect(exists(file) && !exists(folder.root.appendingPathComponent("New")))
        #expect(try operations(lib) == 0)
    }

    @Test func aCopyWithoutItsOriginalStays() async throws {
        let (lib, folder) = try await setup()
        let file = try lib.file("Downloads/a.flac")
        let filed = try lib.store.placeFiled([FilingGroup(folder: "", files: [file])], in: folder, isMove: false)
        try FileManager.default.removeItem(at: file)
        lib.store.undoFiling(filed)
        #expect(exists(filed.files[0].url))
    }

    @Test func anAbsentFolderStopsTheImport() async throws {
        let (lib, folder) = try await setup()
        let files = [try lib.file("Downloads/a.flac"), try lib.file("Downloads/b.flac")]
        try FileManager.default.removeItem(at: folder.root)
        let summary = try await lib.pick(files, preparer: FilingPreparer(folder: folder, isMove: true))
        #expect(summary.stoppedBy as? FilingError == .folderUnavailable && summary.newTracks == 0)
        #expect(files.allSatisfy(exists))
    }

    @Test func aSharedFileStaysOnlyWithASongThatUsesIt() async throws {
        let (lib, folder) = try await setup()
        let sheet = try lib.file("Downloads/a.cue"), audio = try lib.file("Downloads/a.flac")
        let use = SharedFileUse(sourceID: folder.sourceID, songs: ["a.flac"], folder: "")
        let unused = try lib.store.placeShared(sheet, at: "", in: folder, use: use)
        #expect(try !lib.store.settleSharedFile(unused, use: use))
        #expect(!exists(folder.root.appendingPathComponent("a.cue")) && exists(sheet))
        let used = try lib.store.placeShared(sheet, at: "", in: folder, use: use)
        _ = try await lib.pick([audio], preparer: FilingPreparer(folder: folder))
        #expect(try lib.store.settleSharedFile(used, use: use))
        #expect(exists(folder.root.appendingPathComponent("a.cue")))
        #expect(try operations(lib) == 0)
    }
}
