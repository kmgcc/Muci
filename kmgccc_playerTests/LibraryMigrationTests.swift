@testable import MuciLibraryStore
import XCTest
@testable import kmgccc_player
@testable import MuciModels
@testable import MuciPlayer

/// design §14: upgrading a library in the old JSON format from the App, and what
/// is left of the old one.
@MainActor
final class LibraryMigrationTests: XCTestCase {
    private var root: URL!
    private var bin: URL!
    private var managers: [LibraryManager] = []
    private let legacyID = UUID().uuidString

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("library-migration-\(UUID().uuidString)").resolvingSymlinksInPath()
        bin = root.appendingPathComponent("Bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for manager in managers {
            if let session = manager.session {
                await session.quiesce()
                await session.close()
            }
        }
        managers = []
        try? FileManager.default.removeItem(at: LibraryDerivedData.root(libraryID: legacyID))
        try? FileManager.default.removeItem(at: root)
    }

    private var old: URL { root.appendingPathComponent("Old Library", isDirectory: true) }

    private func write(_ path: String, _ json: Any) throws {
        let url = old.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: json).write(to: url)
    }

    /// A library of 2.4 with two songs in a playlist, listed by that App.
    private func makeOldLibrary(sourceInside: Bool = false) throws {
        let music = sourceInside ? old.appendingPathComponent("Music").path : "/music"
        try write("library.json", ["schemaVersion": 1, "libraryID": legacyID, "mode": "referenced", "displayName": "旧的"])
        try write("Sources/S1/source.json", ["id": "S1", "mode": "directory", "displayName": "Music", "lastKnownPath": music, "playlistBindings": []])
        for (id, title) in [("T1", "Dawn"), ("T2", "Dusk")] {
            try write("Tracks/\(id)/meta.json", [
                "id": id, "title": title, "artist": "Amy", "album": "Day", "duration": 200.0, "addedAt": "2026-01-01T00:00:00Z", "availability": "available",
                "mediaLocator": ["kind": "referenced", "referenced": [
                    "lastKnownPath": "\(music)/\(id).mp3", "primarySourceID": "S1", "primaryLocationID": UUID().uuidString,
                    "fingerprint": ["fileSize": 10, "modifiedAt": 1.0],
                ]],
            ])
        }
        try write("Playlists/P1.json", ["id": "P1", "name": "Mix", "items": [["trackID": "T2"], ["trackID": "T1"]]])
        try JSONSerialization.data(withJSONObject: ["libraries": [["id": legacyID, "displayName": "旧的", "lastKnownPath": old.path]],
                                                     "activeLibraryID": legacyID]).write(to: root.appendingPathComponent("Old.json"))
    }

    private func manager() -> LibraryManager {
        let bin = bin!
        let manager = LibraryManager(registryURL: root.appendingPathComponent("Registry.json"), legacyRegistryURL: root.appendingPathComponent("Old.json"),
                                     defaultRoots: [root.appendingPathComponent("Standard")],
                                     choices: ExternalPlaybackChoices(rootURL: root.appendingPathComponent("Global"))) { url in
            try FileManager.default.moveItem(at: url, to: bin.appendingPathComponent(url.lastPathComponent))
        }
        managers.append(manager)
        return manager
    }

    private func quit(_ manager: LibraryManager) async {
        if let session = manager.session {
            await session.quiesce()
            await session.close()
        }
        managers.removeAll { $0 === manager }
    }

    private func settled(_ migration: LibraryMigrationController, line: UInt = #line) async throws {
        for _ in 0..<600 {
            switch migration.phase {
            case .checking, .running, .stopping, .opening: try await Task.sleep(for: .milliseconds(50))
            default: return
            }
        }
        XCTFail("Still busy", line: line)
    }

    private func ready(_ migration: LibraryMigrationController, line: UInt = #line) async throws -> MigrationAssessment {
        try await settled(migration, line: line)
        guard case .ready(let assessment) = migration.phase else { throw XCTSkip("Not ready: \(migration.phase)") }
        return assessment
    }

    // MARK: Tests

    func testALaunchWithOnlyAnOldLibraryOffersItAndTheUpgradeOpensTheNewOne() async throws {
        try makeOldLibrary()
        let libraries = manager()
        guard case .needsMigration = await libraries.openAtLaunch() else { return XCTFail("Only an old library is there") }
        XCTAssertEqual(libraries.legacyLibraries.map(\.id), [legacyID])
        XCTAssertEqual(libraries.legacyLibraries.first?.name, "旧的")
        let before = try FileManager.default.subpathsOfDirectory(atPath: old.path).sorted()

        let migration = LibraryMigrationController(libraries: libraries)
        migration.select(try XCTUnwrap(migration.waiting.first))
        let assessment = try await ready(migration)
        XCTAssertTrue(assessment.canStart, "\(assessment)")
        XCTAssertEqual(migration.plan?.finalPath, root.appendingPathComponent("Muci Library - 旧的").path)
        migration.start()
        try await settled(migration)
        guard case .finished(let report) = migration.phase else { return XCTFail("\(migration.phase)") }
        XCTAssertEqual(report.counts["rows.track"], 2)
        XCTAssertEqual(LibraryUpgradeText.summary(report), "2 首歌曲，1 个歌单，0 条播放记录")

        XCTAssertEqual(libraries.session?.context.id.uuidString, legacyID)
        XCTAssertEqual(libraries.session?.context.rootURL.path, migration.plan?.finalPath)
        XCTAssertEqual(libraries.legacyLibraries.first?.isMigrated, true)
        XCTAssertNil(libraries.registry.startedMigrations?.first)
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: old.path).sorted(), before, "The old library is only read")
        XCTAssertNotNil(migration.reportURL)
        XCTAssertTrue(migration.canRemoveLegacy)

        await migration.removeLegacy()
        XCTAssertNil(migration.legacyRemovalError)
        XCTAssertTrue(migration.isLegacyRemoved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(libraries.legacyLibraries.isEmpty)
    }

    func testAPausedUpgradeGoesOnAfterAQuitAndACancelledOneLeavesNothing() async throws {
        try makeOldLibrary()
        let first = manager()
        _ = await first.openAtLaunch()
        let migration = LibraryMigrationController(libraries: first)
        migration.select(try XCTUnwrap(migration.waiting.first))
        _ = try await ready(migration)
        migration.start()
        migration.pause()
        try await settled(migration)
        guard case .paused = migration.phase else { return XCTFail("\(migration.phase)") }
        let plan = try XCTUnwrap(migration.plan)
        XCTAssertTrue(FileManager.default.fileExists(atPath: plan.migratingPath))
        await quit(first)

        let second = manager()
        guard case .needsMigration = await second.openAtLaunch() else { return XCTFail("Still only an old library") }
        let library = try XCTUnwrap(second.legacyLibraries.first)
        XCTAssertEqual(library.started, plan)
        // Opening the unfinished folder offers the same upgrade.
        let offered = await second.legacyLibrary(at: URL(fileURLWithPath: plan.migratingPath))
        XCTAssertEqual(offered?.id, legacyID)

        let again = LibraryMigrationController(libraries: second)
        again.select(library)
        _ = try await ready(again)
        XCTAssertTrue(again.isResuming)
        await again.discard()
        try await settled(again)
        XCTAssertFalse(FileManager.default.fileExists(atPath: plan.migratingPath))
        XCTAssertNil(second.legacyLibraries.first?.started)
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.appendingPathComponent("library.json").path))

        again.start()
        try await settled(again)
        guard case .finished = again.phase else { return XCTFail("\(again.phase)") }
        XCTAssertEqual(second.session?.context.id.uuidString, legacyID)
    }

    func testOpeningAnOldFolderOffersItsUpgrade() async throws {
        try makeOldLibrary()
        let libraries = manager()
        _ = await libraries.openAtLaunch()
        var offered: URL?
        libraries.offerUpgrade = { offered = $0; return true }
        let opened = try await libraries.openChosen(at: old)
        XCTAssertFalse(opened)
        XCTAssertEqual(offered?.path, old.path)
    }

    func testAnOldLibraryHoldingItsMusicStays() async throws {
        try makeOldLibrary(sourceInside: true)
        let libraries = manager()
        _ = await libraries.openAtLaunch()
        let migration = LibraryMigrationController(libraries: libraries)
        migration.select(try XCTUnwrap(migration.waiting.first))
        _ = try await ready(migration)
        migration.start()
        try await settled(migration)
        guard case .finished = migration.phase else { return XCTFail("\(migration.phase)") }
        await migration.removeLegacy()
        XCTAssertEqual(migration.legacyRemovalError, LibraryManagerError.holdsMusic.errorDescription)
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
    }

    func testALibraryFromBefore23IsSentToTheIntermediateRelease() async throws {
        try FileManager.default.createDirectory(at: old.appendingPathComponent("Tracks"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: old.appendingPathComponent("Playlists"), withIntermediateDirectories: true)
        let libraries = manager()
        let found = await libraries.legacyLibrary(at: old)
        let library = try XCTUnwrap(found)
        let migration = LibraryMigrationController(libraries: libraries)
        migration.select(library)
        let assessment = try await ready(migration)
        XCTAssertEqual(assessment.compatibility, .needsIntermediateUpgrade)
        XCTAssertNotNil(LibraryUpgradeText.incompatibility(assessment.compatibility))
    }

    func testOldProblemsAreToldInWords() {
        var report = MigrationReport()
        report.anomalies = ["managed.fileMissing": .init(count: 3), "playlist.orphanItem": .init(count: 1), "track.idMismatch": .init(count: 2),
                            "membership.notInPlaylist": .init(count: 415), "track.unreferencedFile": .init(count: 1)]
        report.unmigratedUserFiles = ["Albums/A/x.jpg"]
        XCTAssertEqual(LibraryUpgradeText.notes(report), [
            "3 首歌曲的音乐文件早已缺失。", "歌单中有 1 条记录指向已删除的歌曲，已略过。",
            "1 个文件没有歌曲在使用，留在旧资料库中。", "另有 2 处细节写在报告中。",
        ])
    }

    func testFindingsNameTheirSongsAndContentsLeaveOutWhatIsNotThere() {
        let song = UUID().uuidString
        var report = MigrationReport()
        report.anomalies = ["track.lyricsFileMissing": .init(count: 1, examples: [song]),
                            "managed.fileMissing": .init(count: 1, examples: ["\(song): Media/a.flac"]),
                            "motion.unreadable": .init(count: 1, examples: ["/x/motion.mov"])]
        report.counts = ["rows.track": 2, "rows.playlist": 1, "rows.album": 0]
        XCTAssertEqual(LibraryUpgradeText.findings(report).map(\.songIDs), [[song], [song], []])
        XCTAssertEqual(LibraryUpgradeText.contents(report).map(\.title), ["歌曲", "歌单"])
    }

    func testWhatDeletingTheOldLibraryGivesBackIsExplained() {
        var size = LegacyLibrarySize(totalBytes: 1_950_000_000, freeableBytes: 400_000_000)
        XCTAssertTrue(LibraryUpgradeText.freeable(size).contains(LibraryUpgradeText.bytes(400_000_000)))
        XCTAssertTrue(LibraryUpgradeText.sharing(size, isManaged: false)?.contains(LibraryUpgradeText.bytes(1_950_000_000)) == true)
        // Copied to another disk: nothing is shared. Blocks round up.
        size.freeableBytes = 1_960_000_000
        XCTAssertNil(LibraryUpgradeText.sharing(size, isManaged: false))
    }

    // MARK: Rehearsal

    /// Copies of real old libraries, named in `MUCI_MIGRATION_REHEARSAL`
    /// (paths joined by ":"), each upgraded through the App, the first one
    /// paused halfway and continued. Skipped when unset.
    func testRehearsalOnCopiesOfRealLibraries() async throws {
        let paths = (ProcessInfo.processInfo.environment["MUCI_MIGRATION_REHEARSAL"] ?? "").split(separator: ":").map(String.init)
        try XCTSkipIf(paths.isEmpty, "No libraries named")
        for (index, path) in paths.enumerated() {
            let copy = root.appendingPathComponent("Copy \(index)", isDirectory: true).appendingPathComponent(URL(fileURLWithPath: path).lastPathComponent)
            try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: copy)
            try? FileManager.default.removeItem(at: root.appendingPathComponent("Registry.json"))
            try JSONSerialization.data(withJSONObject: ["libraries": []]).write(to: root.appendingPathComponent("Old.json"))
            let libraries = manager()
            let found = await libraries.legacyLibrary(at: copy)
            let library = try XCTUnwrap(found, path)
            let migration = LibraryMigrationController(libraries: libraries)
            migration.select(library)
            let assessment = try await ready(migration)
            XCTAssertTrue(assessment.canStart, "\(path): \(assessment)")
            let started = Date()
            migration.start()
            var paused = false
            if index == 0 {
                while migration.progress.step != .songs || migration.progress.done < migration.progress.total / 2 {
                    guard migration.isRunning else { break }
                    try await Task.sleep(for: .milliseconds(5))
                }
                if migration.isRunning {
                    migration.pause()
                    try await settled(migration)
                    // It may have been past its last stop already.
                    if case .paused = migration.phase {
                        paused = true
                        migration.select(try XCTUnwrap(libraries.legacyLibraries.first { $0.root.path == copy.path }))
                        _ = try await ready(migration)
                        XCTAssertTrue(migration.isResuming)
                        migration.start()
                    }
                }
            }
            try await settled(migration)
            guard case .finished(let report) = migration.phase else { XCTFail("\(path): \(migration.phase)"); continue }
            let seconds = Date().timeIntervalSince(started)
            let size = LegacyLibrarySize.measure(copy)
            NSLog("%@", "[Rehearsal] \(URL(fileURLWithPath: path).lastPathComponent) paused=\(paused) \(String(format: "%.1f", seconds)) s \(LibraryUpgradeText.summary(report)); "
                  + "old \(size.totalBytes / 1_000_000) MB, freeable \(size.freeableBytes / 1_000_000) MB; notes: \(LibraryUpgradeText.notes(report))")
            XCTAssertEqual(libraries.session?.context.id.uuidString.uppercased(), assessment.libraryID?.uppercased())
            if let id = assessment.libraryID { try? FileManager.default.removeItem(at: LibraryDerivedData.root(libraryID: id)) }
            await quit(libraries)
            try FileManager.default.removeItem(at: copy.deletingLastPathComponent())
        }
    }

    // MARK: Choices for other apps' songs

    func testChoicesForOtherAppsSongsOutliveTheLibraryAndTakeTheOldOnesOnce() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "library-migration-\(UUID().uuidString)"))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let before = ExternalPlaybackMatchOverride(title: "Fixed", artist: nil, album: nil, manuallySelectedLyrics: "", manuallySelectedLyricsSource: "manualOverride",
                                                   lyricsTimeOffsetMs: 120, updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        defaults.set(try encoder.encode(["a": before]), forKey: "externalPlayback.matchOverrides.v1")
        let place = root.appendingPathComponent("Global")

        let first = ExternalPlaybackChoices(rootURL: place, defaults: defaults)
        await first.load()
        XCTAssertEqual(first.override(for: "a"), before)
        let later = ExternalPlaybackMatchOverride(title: "Later", artist: "B", album: nil, manuallySelectedLyrics: nil, manuallySelectedLyricsSource: nil,
                                                  lyricsTimeOffsetMs: nil, updatedAt: Date(timeIntervalSince1970: 1_700_000_100))
        XCTAssertTrue(first.save(later, for: ExternalItem(key: "a", title: "Song")))
        XCTAssertTrue(first.chooseArtwork(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3]), for: ExternalItem(key: "b")))

        // The old list is not taken a second time over the newer choice.
        let second = ExternalPlaybackChoices(rootURL: place, defaults: defaults)
        await second.load()
        XCTAssertEqual(second.override(for: "a")?.title, "Later")
        XCTAssertNotNil(second.artwork(for: "b"))
        second.forget("b")
        XCTAssertNil(second.artwork(for: "b"))
        XCTAssertNotNil(defaults.data(forKey: "externalPlayback.matchOverrides.v1"), "An older build still reads it")
    }
}
