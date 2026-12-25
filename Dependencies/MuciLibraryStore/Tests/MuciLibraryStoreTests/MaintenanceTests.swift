import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

@Suite struct MaintenanceTests {
    typealias Fixture = CommandTests.Fixture
    static let day = LibraryStore.maintenanceIntervalMs

    @Test func runsOnceADayAndOnlyAfterChanges() async throws {
        let f = try Fixture()
        let id = try await f.track("A")
        #expect(try f.store.maintenanceDue(now: Self.day))
        _ = try f.store.runMaintenance(searchSyncedSeq: nil, now: Self.day)
        #expect(try !f.store.maintenanceDue(now: Self.day * 3))
        try await f.store.removeTracks([id])
        #expect(try !f.store.maintenanceDue(now: Self.day + 1))
        #expect(try f.store.maintenanceDue(now: Self.day * 2))
    }

    @Test func deletionsStayUntilSearchHasSeenThem() async throws {
        let f = try Fixture()
        let a = try await f.track("A"), b = try await f.track("B")
        try await f.store.removeTracks([a])
        let seen = try f.store.changeSeq()
        try await f.store.removeTracks([b])
        #expect(try f.store.runMaintenance(searchSyncedSeq: nil).tombstones == 0)
        #expect(try f.store.runMaintenance(searchSyncedSeq: seen).tombstones >= 1)
        #expect(try f.column("SELECT entity_id FROM change_tombstone WHERE entity_type = 'track'") == b)
        #expect(try f.column("SELECT tombstone_floor_seq FROM library") == seen)
    }

    @Test func reportsWhatIsWrongAndWhatIsDouble() async throws {
        let f = try Fixture()
        let a = try await f.track("Same  Song", artist: "X", album: "Al"), b = try await f.track("same song", artist: "x", album: "al")
        _ = try await f.track("Same Song", artist: "Y", album: "Al")
        try await f.store.pool.write { db in try db.execute(sql: "UPDATE track SET availability = 'missing' WHERE id = ?", arguments: [b]) }
        let groups = try f.store.duplicateGroups().value
        #expect(groups.map { Set($0.songs.map(\.id)) } == [[a, b]])
        let summary = try f.store.librarySummary().value
        #expect(summary.tracks == 3 && summary.playable == 2 && summary.missing == 1 && summary.duplicateGroups == 1)
        #expect(summary.formats == [LibrarySummary.Format(name: "flac", count: 3)])
        #expect(try f.store.unavailableTracks().value.map(\.id) == [b])
        #expect(try f.store.unavailableTracks(states: ["volumeUnavailable"]).value.isEmpty)
        #expect(try f.store.integrityProblems(full: true).isEmpty)
        let hash = try f.store.storeArtwork(data: Data(repeating: 1, count: 5000), ext: "jpg")
        #expect(!hash.isEmpty)
        let usage = try f.store.storageUsage()
        #expect(usage.artwork.count == 1 && usage.artwork.logical == 5000 && usage.database.logical > 0)
    }

    @Test func backsUpOnceADayAndOnlyAfterChanges() async throws {
        let f = try Fixture()
        let plenty = Int64.max
        #expect(try f.store.automaticBackup(availableBytes: plenty) == (try f.store.changeSeq() > 0 ? .due : .current))
        let id = try await f.track("A")
        #expect(try f.store.automaticBackup(availableBytes: plenty) == .due)
        // A new library starts its own two days.
        #expect(try !f.store.isAutomaticBackupOverdue())
        guard case .noSpace(let required, 5) = try f.store.automaticBackup(availableBytes: 5) else { Issue.record("space not checked"); return }
        #expect(required > LibraryStore.backupReserveBytes)

        try f.store.createBackup()
        let tomorrow = LibraryStore.nowMs() + Self.day + 60_000
        // A day late, the next backup stops waiting for a quiet moment.
        #expect(try !f.store.isAutomaticBackupOverdue(now: tomorrow))
        #expect(try f.store.isAutomaticBackupOverdue(now: tomorrow + Self.day))
        #expect(try f.store.automaticBackup(now: tomorrow, availableBytes: plenty) == .current)
        try await f.store.removeTracks([id])
        #expect(try f.store.automaticBackup(availableBytes: plenty) == .current)
        #expect(try f.store.automaticBackup(now: tomorrow, availableBytes: plenty) == .due)

        // Upkeep is no change of the listener's.
        try f.store.createBackup()
        _ = try f.store.runMaintenance(searchSyncedSeq: nil)
        #expect(try f.store.automaticBackup(now: tomorrow, availableBytes: plenty) == .current)

        _ = try await f.store.setSetting(LibraryStore.automaticBackupKey, .integer(0))
        #expect(try f.store.automaticBackup(now: tomorrow, availableBytes: plenty) == .off)
    }

    private static func backup(_ name: String, at seconds: Double, bytes: Int64 = 100) -> LibraryStore.BackupFile {
        .init(name: name, url: URL(fileURLWithPath: "/Backups/\(name).sqlite"), createdAt: Date(timeIntervalSince1970: seconds), bytes: bytes)
    }

    @Test func dailyBackupsReachBackAboutAMonth() {
        let start = 20_000
        var kept: [LibraryStore.BackupFile] = []
        for day in start..<(start + 120) {
            kept = LibraryStore.retainedBackups([Self.backup("\(day)", at: Double(day) * 86_400)] + kept, databaseBytes: 100)
            #expect(kept.prefix(5).map(\.name) == (0..<5).map { day - $0 }.filter { $0 >= start }.map(String.init))
            #expect(kept.count <= 9)
            let days = kept.compactMap { Int($0.name) }
            #expect(zip(days, days.dropFirst()).allSatisfy { $0 - $1 <= 7 })
            if day >= start + 40 { #expect((26...32).contains(day - days.last!)) }
        }
    }

    @Test func severalBackupsAtOnceLeaveEarlierWeeks() {
        let now = 20_000.0 * 86_400
        let burst = (0..<8).map { Self.backup("now-\($0)", at: now - Double($0) * 60) }
        let weeks = (1...6).map { Self.backup("week-\($0)", at: now - Double($0) * 7 * 86_400) }
        let kept = LibraryStore.retainedBackups(burst + weeks, databaseBytes: 100).map(\.name)
        #expect(kept == ["now-0", "now-1", "now-2", "now-3", "now-4", "now-7", "week-1", "week-2", "week-3"])
    }

    @Test func backupsStayWithinTenDatabasesButOneAlwaysStays() {
        let daily = (0..<5).map { Self.backup("\($0)", at: 1_728_000_000 - Double($0) * 86_400, bytes: 300) }
        #expect(LibraryStore.retainedBackups(daily, databaseBytes: 100).map(\.name) == ["0", "1", "2"])
        #expect(LibraryStore.retainedBackups(daily, databaseBytes: 1).map(\.name) == ["0"])
        #expect(LibraryStore.retainedBackups([], databaseBytes: 100).isEmpty)
    }

    @Test func pruningDeletesOnlyWhatIsNotKept() throws {
        let f = try Fixture()
        let now = 20_000.0 * 86_400
        for day in 0..<7 {
            let url = try f.store.createBackup(named: "day-\(day)").url
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: now - Double(day) * 86_400)], ofItemAtPath: url.path)
        }
        let partial = f.store.backupsURL.appendingPathComponent("stopped.sqlite.partial")
        try Data().write(to: partial)
        // Days 5 and 6 back fall into one week, which keeps its oldest.
        let removed = try f.store.pruneBackups()
        #expect(removed == ["day-5.sqlite"])
        #expect(try f.store.backups().map(\.name) == ["day-0", "day-1", "day-2", "day-3", "day-4", "day-6"])
        #expect(!FileManager.default.fileExists(atPath: partial.path))
    }

    @Test func compensateDeletesReferencedNCMOpAndCleansTrashIgnoreRule() async throws {
        let f = try Fixture()
        let store = f.store
        let out = store.rootURL.appendingPathComponent("converted.m4a")
        let id = try store.beginNCMOutput(to: out)
        try Data("original".utf8).write(to: out)
        try store.markNCMOutputWritten(id, at: out)
        let identity = try #require(FileIdentity.of(out))
        let trackID = try await f.track("Converted")
        let asset: String = try #require(try await store.pool.read { db in
            try String.fetchOne(db, sql: "SELECT media_asset_id FROM track WHERE id = ?", arguments: [trackID])
        })
        try await store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO media_location (id, media_asset_id, kind, last_known_path, is_primary, availability, volume_uuid, file_id, size, mtime_ns)
                VALUES ('loc-ncm', ?, 'referenced', ?, 1, 'available', ?, ?, ?, 0)
                """, arguments: [asset, out.path, identity.volumeUUID, identity.fileID, identity.size])
        }
        // Even if the user later edits the file so its size/digest no longer match,
        // the referenced file is never removed and the pending op row is cleared.
        try Data("edited-audio-bytes".utf8).write(to: out)
        let recovery = try store.compensateFileOperations()
        #expect(recovery.completed.contains(id))
        #expect(FileManager.default.fileExists(atPath: out.path))
        #expect(try await store.pool.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM pending_file_operation WHERE id = ?", arguments: [id]) } == 0)

        let gonePath = store.rootURL.appendingPathComponent("gone.flac").path
        try await store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO ignore_rule (id, volume_uuid, file_id, last_known_path, reason, created_at)
                VALUES ('r-trash', 'VOL-X', 777, ?, 'removed', 0)
                """, arguments: [gonePath])
            try store.insertOperation(db, id: "trash-op", kind: "trash_user_file",
                                      payload: LibraryStore.DeletePayload(path: gonePath, identity: FileIdentity(fileID: 777, size: 1, volumeUUID: "VOL-X"), locationID: nil))
        }
        _ = try store.compensateFileOperations()
        #expect(try await store.pool.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM ignore_rule WHERE id = 'r-trash'") } == 0)
    }

    @Test func executeDeleteAndOrphanFilesRespectManagedCompanionsAndDeletingGC() async throws {
        let f = try Fixture()
        let store = f.store
        let trackID = try await f.track("CueSong")
        let asset: String = try #require(try await store.pool.read { db in
            try String.fetchOne(db, sql: "SELECT media_asset_id FROM track WHERE id = ?", arguments: [trackID])
        })
        let rel = "aa/disc.cue"
        let cueURL = store.media.url(rel)
        try FileManager.default.createDirectory(at: cueURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("REM GENRE Jazz".utf8).write(to: cueURL)
        try await store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO media_companion (media_asset_id, role, managed_path, size, mtime_ns)
                VALUES (?, 'cue', ?, 14, 0)
                """, arguments: [asset, rel])
            try store.queueMediaDeletion(db, managedPath: rel)
        }
        _ = try store.runFileOperations()
        #expect(FileManager.default.fileExists(atPath: cueURL.path))
        #expect(try store.orphanFiles().isEmpty)

        try await store.pool.write { db in
            try LibraryStore.queueCandidate(db, area: .artwork, hash: String(repeating: "a", count: 64), ext: "jpg", size: 10, now: 0)
            try db.execute(sql: "UPDATE pending_file_operation SET state = 'deleting' WHERE kind = 'asset_file_gc'")
            try LibraryStore.cancelCandidate(db, String(repeating: "a", count: 64))
        }
        #expect(try await store.pool.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM pending_file_operation WHERE kind = 'asset_file_gc'") } == 0)
    }
}
