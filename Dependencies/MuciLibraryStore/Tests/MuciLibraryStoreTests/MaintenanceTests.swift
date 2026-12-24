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
}
