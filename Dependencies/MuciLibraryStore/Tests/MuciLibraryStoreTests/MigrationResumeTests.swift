import Foundation
import GRDB
import Synchronization
import Testing
@testable import MuciLibraryStore

/// design §14.4: cancel at a batch boundary and resume; the old library
/// changed while paused → rebuild by old ID, or restart when structural.
@Suite struct MigrationResumeTests {
    let fixture = MigrationMediaTests()

    func library() throws -> URL {
        let old = try fixture.managedLibrary()
        try fixture.write(old, "Playlists/P1.json", ["id": "P1", "name": "Mix", "items": [["trackID": "A"], ["trackID": "B"], ["trackID": "S2"]]])
        return old
    }

    func target() -> URL { fixture.temp("resume-new").appendingPathComponent("Lib.muci-migrating") }

    func rows(_ target: URL, _ sql: String) throws -> [String] {
        let store = try LibraryStore(rootURL: target)
        defer { try? store.pool.close() }
        return try store.pool.read { db in try String.fetchAll(db, sql: sql) }
    }

    @Test func cancelThenResumeMatchesOneRun() throws {
        let old = try library()
        let control = MigrationControl()
        let batches = Atomic<Int>(0)
        let first = target()
        #expect(throws: MigrationError.cancelled) {
            _ = try LegacyMigrator(legacyRoot: old, targetRoot: first, batchSize: 1, control: control) { progress in
                // Stop after the second committed track batch.
                if progress.stage == "tracks", progress.done > 0, batches.add(1, ordering: .relaxed).newValue == 2 { control.cancel() }
            }.run()
        }
        let partial = try rows(first, "SELECT id FROM track")
        #expect(partial.count == 2)
        let resumed = try LegacyMigrator(legacyRoot: old, targetRoot: first, batchSize: 1).run()
        #expect(resumed.failures.isEmpty, "\(resumed.checks.filter { $0.value != "ok" })")

        let once = target()
        let single = try LegacyMigrator(legacyRoot: old, targetRoot: once).run()
        for sql in ["SELECT id || ':' || media_asset_id FROM track ORDER BY id", "SELECT managed_path FROM media_location ORDER BY managed_path",
                    "SELECT playlist_id || ':' || track_id || ':' || position FROM playlist_entry ORDER BY 1"] {
            #expect(try rows(first, sql) == rows(once, sql), "\(sql)")
        }
        #expect(resumed.counts["tracks"] == single.counts["tracks"])
        #expect(resumed.files.mediaCloned + resumed.files.mediaCopied + resumed.files.mediaAlreadyPlaced == 3)
    }

    @Test func changedTracksAreRebuiltByOldID() throws {
        let old = try library()
        let dest = target()
        let first = try LegacyMigrator(legacyRoot: old, targetRoot: dest).run()
        #expect(first.failures.isEmpty)

        // While paused, the old App changed one title, replaced one managed
        // file with a different one and removed a track.
        var meta = try JSONSerialization.jsonObject(with: Data(contentsOf: old.appendingPathComponent("Tracks/A/meta.json"))) as! [String: Any]
        meta["title"] = "Plain (edited)"
        try fixture.write(old, "Tracks/A/meta.json", meta)
        try fixture.bytes(old, "Tracks/B/audio.wv", "a longer replacement file")
        try FileManager.default.removeItem(at: old.appendingPathComponent("Tracks/C"))
        #expect(try LegacyMigrator.resumeDecision(legacyRoot: old, target: dest) != .unchanged)

        let again = try LegacyMigrator(legacyRoot: old, targetRoot: dest).run()
        #expect(again.failures.isEmpty, "\(again.checks.filter { $0.value != "ok" })")
        #expect(again.reprocessedTracks == 3 && again.restartedBecause == nil)
        #expect(try rows(dest, "SELECT title FROM track WHERE id = 'A'") == ["Plain (edited)"])
        #expect(try rows(dest, "SELECT id FROM track WHERE id = 'C'").isEmpty)
        let store = try LibraryStore(rootURL: dest)
        #expect(try String(contentsOf: store.media.url("b/B.wv"), encoding: .utf8) == "a longer replacement file")
        try store.pool.close()
        // Rebuilt playlists keep their members; the removed track drops out.
        #expect(try rows(dest, "SELECT track_id FROM playlist_entry ORDER BY position") == ["A", "B", "S2"])
        // The manifest now describes the changed library: nothing left to do.
        #expect(try LegacyMigrator.resumeDecision(legacyRoot: old, target: dest) == .unchanged)
        // Counts are not doubled by the second pass.
        #expect(again.counts["tracks"] == first.counts["tracks"].map { $0 + 2 })
    }

    @Test func structuralChangeRestartsFromScratch() throws {
        let old = try library()
        let dest = target()
        _ = try LegacyMigrator(legacyRoot: old, targetRoot: dest).run()
        try fixture.write(old, "library.json", ["schemaVersion": 1, "libraryID": "LIB-M", "mode": "managed", "displayName": "Renamed"])
        let again = try LegacyMigrator(legacyRoot: old, targetRoot: dest).run()
        #expect(again.failures.isEmpty)
        #expect(again.restartedBecause?.contains("library.json") == true)
        #expect(try rows(dest, "SELECT display_name FROM library") == ["Renamed"])
    }

    @Test func removedArtistFolderRestarts() throws {
        let old = try library()
        try fixture.write(old, "Artists/AR1/meta.json", ["id": "AR1", "canonicalName": "artist", "displayName": "Artist"])
        let dest = target()
        _ = try LegacyMigrator(legacyRoot: old, targetRoot: dest).run()
        try FileManager.default.removeItem(at: old.appendingPathComponent("Artists/AR1"))
        let again = try LegacyMigrator(legacyRoot: old, targetRoot: dest).run()
        #expect(again.restartedBecause == "Artists folder removed: AR1")
        #expect(again.failures.isEmpty, "\(again.checks.filter { $0.value != "ok" })")
    }

    @Test func progressCountsUpAcrossStopsAndVerification() throws {
        let old = try library()
        let dest = target()
        let control = MigrationControl()
        #expect(throws: MigrationError.cancelled) {
            _ = try LegacyMigrator(legacyRoot: old, targetRoot: dest, batchSize: 1, control: control) { progress in
                if progress.stage == "tracks", progress.done == 1 { control.cancel() }
            }.run()
        }
        let seen = Mutex<[MigrationProgress]>([])
        _ = try LegacyMigrator(legacyRoot: old, targetRoot: dest, batchSize: 1) { progress in seen.withLock { $0.append(progress) } }.run()
        let tracks = seen.withLock { $0.filter { $0.stage == "tracks" && $0.total > 0 } }
        #expect(tracks.first?.done ?? 0 > 0)
        #expect(tracks.last.map { $0.done == $0.total } == true)
        let verify = seen.withLock { $0.filter { $0.stage == "verify" } }
        #expect(verify.last.map { $0.total > 0 && $0.done == $0.total } == true)

        // Stopping while it verifies keeps the finished stages.
        let second = MigrationControl()
        #expect(throws: MigrationError.cancelled) {
            _ = try LegacyMigrator(legacyRoot: old, targetRoot: dest, control: second) { progress in
                if progress.stage == "verify" { second.cancel() }
            }.run()
        }
        #expect(try LegacyMigrator(legacyRoot: old, targetRoot: dest).run().failures.isEmpty)
    }

    @Test func enablingChecksTheOldLibraryAgain() throws {
        let old = try library()
        let dest = target()
        let final = dest.deletingLastPathComponent().appendingPathComponent("New Library")
        let registryURL = dest.deletingLastPathComponent().appendingPathComponent("registry.json")
        var registry = LibraryRegistryV2()
        registry.startedMigrations = [.init(legacyID: "LIB-M", legacyPath: old.path, migratingPath: dest.path, finalPath: final.path)]
        try registry.save(registryURL)
        _ = try LegacyMigrator(legacyRoot: old, targetRoot: dest).run()

        try fixture.write(old, "Playlists/P2.json", ["id": "P2", "name": "Later", "items": []])
        func enable() throws -> Bool {
            try MigrationCommit.enable(registryURL: registryURL, legacyRoot: old, legacyID: "LIB-M", migrating: dest, final: final)
        }
        #expect(try !enable())
        #expect(FileManager.default.fileExists(atPath: dest.path))
        _ = try LegacyMigrator(legacyRoot: old, targetRoot: dest).run()
        #expect(try enable())
        registry = try LibraryRegistryV2.load(registryURL)
        #expect(registry.activeLibraryID == "LIB-M" && registry.startedMigrations == [])
        #expect(try rows(final, "SELECT id FROM playlist WHERE id = 'P2'") == ["P2"])
    }

    @Test func clonesAreNotFreeable() throws {
        let folder = fixture.temp("size")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("a.bin")
        try Data((0..<4_194_304).map { _ in UInt8.random(in: 0...255) }).write(to: file)
        #expect(LegacyLibrarySize.measure(folder).totalBytes == 4_194_304)
        #expect(LegacyLibrarySize.measure(folder).freeableBytes >= 4_194_304)
        guard MigrationAssessment.supportsCloning(folder) else { return }
        let clone = fixture.temp("size-clone")
        try #require(clonefile(file.path, clone.path, 0) == 0)
        defer { try? FileManager.default.removeItem(at: clone) }
        #expect(LegacyLibrarySize.measure(folder).totalBytes == 4_194_304)
        #expect(LegacyLibrarySize.measure(folder).freeableBytes < 1_000_000)
    }
}
