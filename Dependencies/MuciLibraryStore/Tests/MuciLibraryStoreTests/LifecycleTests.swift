import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// design §14.6 commit point, §14.4 resume decision, §16.3 copies.
@Suite struct LifecycleTests {
    func temp() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func verifiedMigration(in parent: URL, name: String = "Music") throws -> (migrating: URL, final: URL, id: String) {
        let migrating = parent.appendingPathComponent("\(name).muci-migrating")
        let store = try LibraryStore.create(at: migrating, name: name)
        try store.pool.write { db in try db.execute(sql: "INSERT INTO migration_state (key, value) VALUES ('phase', 'verified')") }
        try store.pool.write { db in
            try db.execute(sql: "INSERT INTO migration_state (key, value) VALUES ('report', '{}'), ('stage.tracks', 'done'), ('tracks.cursor', 'x'), (?, 'y')",
                           arguments: ["vote\u{1}i\u{1}a\u{1}t"])
            try db.execute(sql: "INSERT INTO migration_source_item (relative_path, size, mtime_ns, file_id) VALUES ('library.json', 1, 1, 1)")
        }
        let id = try store.pool.read { db in try String.fetchOne(db, sql: "SELECT id FROM library")! }
        try store.pool.close()
        return (migrating, parent.appendingPathComponent(name), id)
    }

    func phase(_ root: URL) throws -> String? { try MigrationCommit.libraryIdentity(at: root).phase }

    @Test func fullCommit() throws {
        let parent = try temp(), registry = parent.appendingPathComponent("LibraryRegistry-v2.json")
        let (migrating, final, id) = try verifiedMigration(in: parent)
        try MigrationCommit.commit(registryURL: registry, legacyID: "old", migrating: migrating, final: final)
        let saved = try LibraryRegistryV2.load(registry)
        #expect(saved.activeLibraryID == id && saved.pendingMigration == nil && saved.entries.map(\.path) == [final.path])
        #expect(!FileManager.default.fileExists(atPath: migrating.path))
        #expect(try phase(final) == "committed")
        #expect(try MigrationCommit.recover(registryURL: registry) == .nothingPending)
        // Only the outcome and the report of the upgrade are kept.
        let store = try LibraryStore(rootURL: final)
        #expect(try store.pool.read { db in try String.fetchAll(db, sql: "SELECT key FROM migration_state ORDER BY key") } == ["phase", "report"])
        #expect(try store.pool.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM migration_source_item") } == 0)
    }

    @Test func crashAfterEachStepRecovers() throws {
        for step in [1, 2] {
            let parent = try temp(), registry = parent.appendingPathComponent("LibraryRegistry-v2.json")
            let (migrating, final, id) = try verifiedMigration(in: parent)
            try MigrationCommit.commit(registryURL: registry, legacyID: "old", migrating: migrating, final: final, crashAfterStep: step)
            #expect(try LibraryRegistryV2.load(registry).pendingMigration != nil)
            let outcome = try MigrationCommit.recover(registryURL: registry)
            #expect(outcome == (step == 1 ? .redidRenameAndRegistry : .finishedRegistry))
            let saved = try LibraryRegistryV2.load(registry)
            #expect(saved.activeLibraryID == id && saved.pendingMigration == nil)
            #expect(try phase(final) == "committed")
            #expect(try MigrationCommit.recover(registryURL: registry) == .nothingPending)
        }
    }

    @Test func occupiedNameAndLostArtifacts() throws {
        let parent = try temp(), registry = parent.appendingPathComponent("LibraryRegistry-v2.json")
        let (migrating, final, _) = try verifiedMigration(in: parent)
        // Another library already has the final name: never overwritten, pendingMigration cleared.
        try LibraryStore.create(at: final, name: "Other").pool.close()
        #expect(throws: MigrationCommitError.targetExists) {
            try MigrationCommit.commit(registryURL: registry, legacyID: "old", migrating: migrating, final: final)
        }
        #expect(try LibraryRegistryV2.load(registry).pendingMigration == nil)
        #expect(try MigrationCommit.recover(registryURL: registry) == .nothingPending)
        #expect(FileManager.default.fileExists(atPath: migrating.path))
        #expect(try MigrationCommit.libraryIdentity(at: final).name == "Other")

        // Simulated crash after step 1 where something else later took the final name.
        var crashed = try LibraryRegistryV2.load(registry)
        crashed.pendingMigration = .init(legacyID: "old", migratingPath: migrating.path, finalPath: final.path,
                                         newLibraryID: try MigrationCommit.libraryIdentity(at: migrating).id, state: "renaming")
        try crashed.save(registry)
        #expect(try MigrationCommit.recover(registryURL: registry) == .nameTaken)

        // Both gone: the entry is dropped.
        try FileManager.default.removeItem(at: migrating)
        try FileManager.default.removeItem(at: final)
        #expect(try MigrationCommit.recover(registryURL: registry) == .artifactsLost)
        #expect(try LibraryRegistryV2.load(registry).pendingMigration == nil)
    }

    @Test func unverifiedMigrationIsNotEnabled() throws {
        let parent = try temp(), registry = parent.appendingPathComponent("LibraryRegistry-v2.json")
        let migrating = parent.appendingPathComponent("M.muci-migrating")
        try LibraryStore.create(at: migrating, name: "M").pool.close()
        #expect(throws: MigrationCommitError.notVerified) {
            try MigrationCommit.commit(registryURL: registry, legacyID: "old", migrating: migrating, final: parent.appendingPathComponent("M"))
        }
    }

    @Test func copiesAndMovesAreTold() throws {
        let parent = try temp()
        let original = parent.appendingPathComponent("A")
        var store: LibraryStore? = try LibraryStore.create(at: original, name: "A")
        try store!.recordFileIdentity()
        let (id, instance) = try store!.pool.read { db in (try String.fetchOne(db, sql: "SELECT id FROM library")!, try String.fetchOne(db, sql: "SELECT instance_id FROM library")!) }
        #expect(try store!.checkOpenIdentity(registry: LibraryRegistryV2()) == .same)
        try store!.pool.close(); store = nil
        var registry = LibraryRegistryV2()
        registry.entries = [.init(id: id, instanceID: instance, displayName: "A", path: original.path, format: "v2")]

        // Finder copy (clone) while the original still exists.
        let copy = parent.appendingPathComponent("A copy")
        try FileManager.default.copyItem(at: original, to: copy)
        let copied = try LibraryStore(rootURL: copy)
        #expect(try copied.checkOpenIdentity(registry: registry) == .copyOf(original: original.path))
        try copied.becomeNewLibrary()
        #expect(try copied.checkOpenIdentity(registry: registry) == .same)
        #expect(try copied.pool.read { db in try String.fetchOne(db, sql: "SELECT id FROM library") } != id)
        try copied.pool.close()

        // Moved: the original location is gone.
        let moved = parent.appendingPathComponent("B")
        try FileManager.default.moveItem(at: original, to: moved)
        let reopened = try LibraryStore(rootURL: moved)
        // Same volume move keeps the file ID: identity unchanged.
        #expect(try reopened.checkOpenIdentity(registry: registry) == .same)
        try reopened.pool.writeWithoutTransaction { db in _ = try db.checkpoint(.truncate) }
        try reopened.pool.close()

        // Restored from another place (new file ID, no original): moved.
        let elsewhere = parent.appendingPathComponent("C")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try Data(contentsOf: moved.appendingPathComponent("Library.sqlite")).write(to: elsewhere.appendingPathComponent("Library.sqlite"))
        try FileManager.default.removeItem(at: moved)
        registry.entries[0].path = moved.path
        #expect(try LibraryStore(rootURL: elsewhere).checkOpenIdentity(registry: registry) == .moved)
    }

    @Test func copyWithMatchingOwnIdentityIsStillDetected() throws {
        let parent = try temp()
        defer { try? FileManager.default.removeItem(at: parent) }
        let original = parent.appendingPathComponent("Original")
        let store = try LibraryStore.create(at: original, name: "Original")
        try store.recordFileIdentity()
        let (id, instance) = try store.pool.read { db in
            (try String.fetchOne(db, sql: "SELECT id FROM library")!,
             try String.fetchOne(db, sql: "SELECT instance_id FROM library")!)
        }
        try store.pool.close()

        var registry = LibraryRegistryV2()
        registry.entries = [.init(id: id, instanceID: instance, displayName: "Original", path: original.path, format: "v2")]

        // Simulate a copy whose stored db_file_identity matches its own file while the registered original still exists.
        let copy = parent.appendingPathComponent("Copy")
        try FileManager.default.copyItem(at: original, to: copy)
        let copied = try LibraryStore(rootURL: copy)
        try copied.recordFileIdentity()
        #expect(try copied.checkOpenIdentity(registry: registry) == .copyOf(original: original.path))
        try copied.pool.close()

        let origStore = try LibraryStore(rootURL: original)
        #expect(try origStore.checkOpenIdentity(registry: registry) == .same)
        try origStore.pool.close()
    }

    @Test func resumeDecisionFollowsWhatChanged() throws {
        let parent = try temp()
        let legacy = parent.appendingPathComponent("Old")
        let tracks = legacy.appendingPathComponent("Tracks")
        try FileManager.default.createDirectory(at: tracks, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: legacy.appendingPathComponent("library.json"))
        for i in 0..<20 { try Data("{\"i\":\(i)}".utf8).write(to: tracks.appendingPathComponent("\(i).json")) }
        let target = parent.appendingPathComponent("Old.muci-migrating")
        let store = try LibraryStore.create(at: target, name: "Old")
        try store.pool.write { db in
            for entry in LegacyMigrator.statTree(legacy) {
                try db.execute(sql: "INSERT INTO migration_source_item (relative_path, size, mtime_ns, file_id) VALUES (?, ?, ?, ?)",
                               arguments: [entry.path, entry.size, entry.mtimeNs, entry.fileID])
            }
        }
        #expect(try LegacyMigrator.resumeDecision(legacyRoot: legacy, target: target) == .unchanged)
        // The old app saved one track (new file replaces old: new file ID).
        try Data("{\"i\":3,\"edited\":true}".utf8).write(to: tracks.appendingPathComponent("3.json"), options: .atomic)
        try FileManager.default.removeItem(at: tracks.appendingPathComponent("7.json"))
        let decision = try LegacyMigrator.resumeDecision(legacyRoot: legacy, target: target)
        #expect(decision == .reprocess(["Tracks/3.json", "Tracks/7.json"]), "\(decision)")
        for i in 10..<15 { try FileManager.default.removeItem(at: tracks.appendingPathComponent("\(i).json")) }
        if case .restart = try LegacyMigrator.resumeDecision(legacyRoot: legacy, target: target) {} else { Issue.record("expected restart above 20 %") }
        try Data("{\"mode\":\"managed\"}".utf8).write(to: legacy.appendingPathComponent("library.json"))
        let last = try LegacyMigrator.resumeDecision(legacyRoot: legacy, target: target)
        #expect(last == .restart("structural change: library.json"), "\(last)")
    }
}

/// §16.2 session open: identity recorded once, reads run off the caller.
@Suite struct SessionOpenTests {
    @Test func openSessionRecordsIdentityAndReadsAsync() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("so-\(UUID().uuidString)")
        try LibraryStore.create(at: root, name: "S").close()
        let first = try LibraryStore.openSession(at: root, registry: LibraryRegistryV2())
        #expect(first.identity == .firstOpen)
        #expect(first.info.displayName == "S" && first.info.mode == "referenced")
        let count = try await first.store.reading { try $0.trackCount() }
        #expect(count == 0)
        try first.store.close()
        let second = try LibraryStore.openSession(at: root, registry: LibraryRegistryV2())
        #expect(second.identity == .same)
        try second.store.close()
    }
}
