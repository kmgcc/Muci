import Foundation
import GRDB
import Synchronization
import Testing
@testable import MuciLibraryStore

/// design §11.2, §15 and specification §16.4: what a library does when its
/// database cannot be written, cannot be read, or loses its disk.
@Suite struct DatabaseFailureTests {
    func temp() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("df-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func names(_ store: LibraryStore) throws -> Set<String> { Set(try store.playlistRecords().value.map(\.name)) }

    func walBytes(_ root: URL) -> Int64 { LibraryStore.measure(root.appendingPathComponent("Library.sqlite-wal")).logical }

    /// Overwrites one page of the closed database file.
    func scribble(_ root: URL, page: Int) throws {
        let handle = try FileHandle(forWritingTo: root.appendingPathComponent("Library.sqlite"))
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(page - 1) * 4096)
        try handle.write(contentsOf: Data(repeating: 0xA5, count: 4096))
    }

    // MARK: Writing

    @Test func aFullDatabaseFailsOnlyTheCommandThatNeedsRoom() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore.create(at: root, name: "Full")
        _ = try await store.createPlaylist(name: "Before")
        let seq = try store.changeSeq()
        try await store.pool.writeWithoutTransaction { db in
            let pages = try Int.fetchOne(db, sql: "PRAGMA page_count")!
            try db.execute(sql: "PRAGMA max_page_count = \(pages)")
        }
        var failure: (any Error)?
        for index in 0..<200 where failure == nil {
            do { _ = try await store.createPlaylist(name: String(repeating: "长", count: 2_000) + "\(index)") } catch { failure = error }
        }
        #expect(LibraryStoreError.isOutOfSpace(try #require(failure)))
        #expect(!LibraryStoreError.isDamage(try #require(failure)))
        let kept = try names(store), keptSeq = try store.changeSeq()
        #expect(kept.contains("Before") && keptSeq >= seq)
        #expect(try store.integrityProblems(full: true).isEmpty)

        // Room again: the same command goes through, one sequence later.
        try await store.pool.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA max_page_count = 1000000") }
        _ = try await store.createPlaylist(name: "After")
        #expect(try names(store) == kept.union(["After"]))
        #expect(try store.changeSeq() == keptSeq + 1)
    }

    /// One full disk is one answer, not a failure for every file left.
    @Test(arguments: [true, false]) func aFullDiskEndsAnImportAndKeepsWhatCameIn(whileCopying: Bool) async throws {
        let lib = try ImportTests.Library()
        for index in 0..<60 { try lib.file(String(format: "%02d.flac", index)) }
        let source = try await lib.source()
        let files = DirectoryBatchSequence(roots: [ImportRoot(url: lib.music, sourceID: source)], batchSize: 10)
        let committed = Mutex(0)
        let summary = try await lib.store.importFiles(from: files, to: ImportDestination(isManual: true),
                                                      preparer: FullDisk(isFull: { whileCopying && committed.withLock { $0 } > 0 }),
                                                      onBatchCommitted: { batch in
            committed.withLock { $0 += batch.insertedTrackIDs.count }
            guard !whileCopying else { return }
            try? lib.store.pool.writeWithoutTransaction { db in
                let pages = try Int.fetchOne(db, sql: "PRAGMA page_count")!
                try db.execute(sql: "PRAGMA max_page_count = \(pages)")
            }
        })
        #expect(LibraryStoreError.isOutOfSpace(try #require(summary.stoppedBy)))
        #expect(!summary.isComplete && summary.failed == 0)
        #expect(summary.imported > 0 && summary.imported < 60)
        #expect(try lib.store.trackCount() == summary.newTracks)
        #expect(try lib.store.sourcesWithoutSongs([source]).isEmpty)

        // Room again: the rest comes in, nothing twice.
        try await lib.store.pool.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA max_page_count = 1000000") }
        let rest = try await lib.scan(source)
        #expect(rest.isComplete && rest.failed == 0)
        #expect(try lib.store.trackCount() == 60)
        #expect(try lib.store.integrityProblems(full: true).isEmpty)
    }

    @Test func aRefusedCopyCountsAsAFullDisk() {
        #expect(LibraryStoreError.isOutOfSpace(ManagedMediaError.insufficientSpace(needed: 77_180, available: 60_813_312)))
        #expect(LibraryStoreError.isOutOfSpace(HashFileAreaError.insufficientSpace(needed: 1, available: 0)))
        #expect(!LibraryStoreError.isOutOfSpace(ManagedMediaError.copyMismatch("a/A.mp3")))
        #expect(!LibraryStoreError.isOutOfSpace(HashFileAreaError.copyMismatch))
    }

    private struct FullDisk: ImportPreparer {
        var isFull: @Sendable () -> Bool

        func prepare(_ request: ImportRequest, in store: LibraryStore) async throws -> PreparedImport {
            if isFull() { throw CocoaError(.fileWriteOutOfSpace) }
            var prepared = try await ImportTests.TestPreparer().prepare(request, in: store)
            // Enough text that a page runs out soon.
            if case .media(var media) = prepared {
                media.originalFileName += String(repeating: "长", count: 2_000)
                prepared = .media(media)
            }
            return prepared
        }
    }

    @Test func aForeignWriterIsWaitedForAndThenReported() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore.create(at: root, name: "Busy")
        var configuration = Configuration()
        configuration.allowsUnsafeTransactions = true
        let other = try DatabaseQueue(path: root.appendingPathComponent("Library.sqlite").path, configuration: configuration)
        try await other.writeWithoutTransaction { db in try db.execute(sql: "BEGIN IMMEDIATE") }
        // Reading goes on meanwhile.
        #expect(try names(store).isEmpty)
        do {
            _ = try await store.createPlaylist(name: "Blocked")
            Issue.record("The other writer holds the database")
        } catch let error as DatabaseError {
            #expect(error.resultCode.primaryResultCode == .SQLITE_BUSY)
        }
        try await other.writeWithoutTransaction { db in try db.execute(sql: "ROLLBACK") }
        _ = try await store.createPlaylist(name: "Free")
        #expect(try names(store) == ["Free"])
    }

    /// A reader that stays keeps the log from being reused; once it is gone
    /// the log stops growing.
    @Test func theLogStopsGrowingOnceALongReaderIsGone() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore.create(at: root, name: "Log")
        let playlist = try await store.createPlaylist(name: "P")
        _ = playlist
        func write(_ rounds: Int) async throws {
            for round in 0..<rounds {
                try await store.setSetting("filler", .text(String(repeating: "x", count: 200_000) + "\(round)"))
            }
        }
        let snapshot = try store.pool.makeSnapshot()
        try await write(60)
        try store.checkpoint()
        let held = walBytes(root)
        #expect(held > 8 << 20)
        #expect(try await snapshot.read { db in try String.fetchOne(db, sql: "SELECT value FROM library_setting WHERE key = 'filler'") } == nil)
        try snapshot.close()

        try store.checkpoint()
        try await write(30)
        #expect(walBytes(root) <= held + (1 << 20))
        #expect(try store.integrityProblems(full: true).isEmpty)
    }

    // MARK: Upgrading

    @Test func aFailedUpgradeLeavesTheLibraryAsItWas() async throws {
        struct Broken: Error {}
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore.create(at: root, name: "Upgrade")
        _ = try await store.createPlaylist(name: "Kept")
        try store.close()
        let step = SchemaStep(version: Schema.currentVersion + 1) { db in
            try db.execute(sql: "CREATE TABLE half_done (id INTEGER PRIMARY KEY) STRICT; DELETE FROM playlist")
            throw Broken()
        }
        #expect(throws: Broken.self) { _ = try LibraryStore(rootURL: root, schemaSteps: Schema.steps + [step]) }

        let again = try LibraryStore.open(at: root)
        #expect(try names(again) == ["Kept"])
        #expect(try await again.pool.read { db in try !db.tableExists("half_done") })
        #expect(!again.schemaState.needsUpgrade)
        #expect(LibraryStore.backups(at: root).count == 1)
        try again.close()
    }

    // MARK: Damage

    /// A library with a backup of one playlist and a later second one.
    private func backedUp(_ root: URL) async throws -> (id: String, backup: URL) {
        let store = try LibraryStore.create(at: root, name: "Damaged")
        _ = try await store.createPlaylist(name: "Before")
        let backup = try store.createBackup(named: "point")
        _ = try await store.createPlaylist(name: "Later")
        // The system's SQLite keeps the log after closing: what it holds
        // would hide damage to the file.
        try await store.pool.writeWithoutTransaction { db in _ = try db.checkpoint(.truncate) }
        try store.close()
        return (backup.libraryID, backup.url)
    }

    private func expectRecovery(_ root: URL, _ id: String) throws {
        let backup = try #require(LibraryStore.newestUsableBackup(at: root, of: id))
        #expect(backup.name == "point")
        let kept = try LibraryStore.replaceDamagedDatabase(at: root, with: backup.url, of: id)
        #expect(kept.deletingLastPathComponent().lastPathComponent == "Damaged")
        let store = try LibraryStore.open(at: root)
        #expect(try names(store) == ["Before"])
        #expect(try store.libraryInfo().id == id)
        #expect(try store.integrityProblems(full: true).isEmpty)
        #expect(try store.backups().map(\.name) == ["point"])
        try store.close()
    }

    @Test func aBrokenFileIsToldApartAndReplacedByABackup() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let (id, _) = try await backedUp(root)
        try scribble(root, page: 1)
        for attempt in [{ _ = try LibraryStore.open(at: root) }, { _ = try LibraryFolder.inspect(root) }] as [() throws -> Void] {
            do {
                try attempt()
                Issue.record("The file is broken")
            } catch { #expect(LibraryStoreError.isDamage(error), "\(error)") }
        }
        // Neither attempt changed the backup or held on to the library.
        try expectRecovery(root, id)
        let damaged = try FileManager.default.subpathsOfDirectory(atPath: root.appendingPathComponent("Damaged").path)
        #expect(damaged.contains { $0.hasSuffix("/Library.sqlite") })
    }

    @Test func anEmptiedOrMissingFileIsNeverTakenForANewLibrary() async throws {
        for isGone in [false, true] {
            let root = try temp()
            defer { try? FileManager.default.removeItem(at: root) }
            let (id, _) = try await backedUp(root)
            let file = root.appendingPathComponent("Library.sqlite")
            if isGone { try FileManager.default.removeItem(at: file) } else { try Data().write(to: file) }
            #expect(throws: LibraryStoreError.damaged) { _ = try LibraryStore.open(at: root) }
            #expect(throws: LibraryStoreError.damaged) { _ = try LibraryFolder.inspect(root) }
            try expectRecovery(root, id)
        }
    }

    /// The first pages are fine, so it opens; a backup cannot be copied into
    /// it because the state before cannot be backed up.
    @Test func damageDeepInsideIsFoundByTheCheckAndRecovered() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let (id, backup) = try await backedUp(root)
        let before = try LibraryStore.open(at: root)
        let page = try await before.pool.read { db in try Int.fetchOne(db, sql: "SELECT rootpage FROM sqlite_master WHERE type = 'table' AND name = 'playback_event'") }
        #expect(try await before.pool.read { db in try Int.fetchOne(db, sql: "PRAGMA page_size") } == 4096)
        try before.close()
        try scribble(root, page: #require(page))
        let store = try LibraryStore.open(at: root)
        let problems = (try? store.integrityProblems()) ?? ["not readable"]
        #expect(!problems.isEmpty)
        #expect(throws: (any Error).self) { _ = try store.restore(from: backup) }
        try store.close()
        try expectRecovery(root, id)
    }

    @Test func aRecoveryThatStoppedHalfWayIsDoneAgain() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let (id, backup) = try await backedUp(root)
        // As if the App had been killed after moving the damaged file away.
        let away = root.appendingPathComponent("Damaged/earlier")
        try FileManager.default.createDirectory(at: away, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: root.appendingPathComponent("Library.sqlite"), to: away.appendingPathComponent("Library.sqlite"))
        try FileManager.default.copyItem(at: backup, to: root.appendingPathComponent("Library.sqlite.restoring"))
        #expect(throws: LibraryStoreError.damaged) { _ = try LibraryStore.open(at: root) }
        try expectRecovery(root, id)
        #expect(FileManager.default.fileExists(atPath: away.appendingPathComponent("Library.sqlite").path))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Library.sqlite.restoring").path))
    }

    @Test func aBrokenOrForeignBackupReplacesNothing() async throws {
        let root = try temp(), other = try temp()
        defer { for url in [root, other] { try? FileManager.default.removeItem(at: url) } }
        let (id, backup) = try await backedUp(root)
        let foreign = try await backedUp(other).backup
        #expect(throws: BackupError.wrongLibrary) { _ = try LibraryStore.replaceDamagedDatabase(at: root, with: foreign, of: id) }
        try Data(repeating: 0, count: 50_000).write(to: backup)
        #expect(throws: (any Error).self) { _ = try LibraryStore.replaceDamagedDatabase(at: root, with: backup, of: id) }
        #expect(LibraryStore.newestUsableBackup(at: root, of: id) == nil)
        let store = try LibraryStore.open(at: root)
        #expect(try names(store) == ["Before", "Later"])
        // Not while the library is open.
        #expect(throws: LibraryLeaseError.self) { _ = try LibraryStore.replaceDamagedDatabase(at: root, with: foreign) }
        try store.close()
    }

    // MARK: Real volumes

    /// A small disk image. `VOLUME_TESTS=1` runs these.
    private final class Volume {
        let folder: URL, mount: URL, image: URL
        init(megabytes: Int) throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("vol-\(UUID().uuidString)")
            mount = folder.appendingPathComponent("mnt")
            image = folder.appendingPathComponent("disk.dmg")
            try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
            try Self.run("create", "-size", "\(megabytes)m", "-fs", "APFS", "-volname", "MuciTest", image.path)
            try attach()
        }
        func attach(readOnly: Bool = false) throws {
            try Self.run(["attach", image.path, "-nobrowse", "-mountpoint", mount.path] + (readOnly ? ["-readonly"] : []))
        }
        func detach() throws { try Self.run("detach", mount.path, "-force") }
        deinit {
            try? detach()
            try? FileManager.default.removeItem(at: folder)
        }
        static func run(_ arguments: String...) throws { try run(arguments) }
        static func run(_ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
        }
    }

    static let usesVolumes = ProcessInfo.processInfo.environment["VOLUME_TESTS"] != nil

    @Test(.enabled(if: usesVolumes)) func aFullDiskIsReportedAndTheLibraryGoesOnOnceThereIsRoom() async throws {
        let volume = try Volume(megabytes: 40), root = volume.mount.appendingPathComponent("L")
        let store = try LibraryStore.create(at: root, name: "Volume")
        _ = try await store.createPlaylist(name: "Before")
        let filler = volume.mount.appendingPathComponent("filler")
        FileManager.default.createFile(atPath: filler.path, contents: nil)
        let handle = try FileHandle(forWritingTo: filler)
        for size in [1 << 20, 1 << 14, 1 << 12] { while (try? handle.write(contentsOf: Data(count: size))) != nil {} }
        try? handle.close()

        var failure: (any Error)?
        for index in 0..<400 where failure == nil {
            do { try await store.setSetting("filler\(index)", .text(String(repeating: "x", count: 100_000))) } catch { failure = error }
        }
        #expect(LibraryStoreError.isOutOfSpace(try #require(failure)), "\(String(describing: failure))")
        #expect(try names(store) == ["Before"])
        try FileManager.default.removeItem(at: filler)
        _ = try await store.createPlaylist(name: "After")
        #expect(try names(store) == ["Before", "After"])
        #expect(try store.integrityProblems(full: true).isEmpty)
        try store.close()
    }

    /// Copied from another disk, so every file takes real space.
    @Test(.enabled(if: usesVolumes), arguments: [40, 110])
    func aManagedImportStopsBeforeTheReserveIsUsed(megabytes: Int) async throws {
        let volume = try Volume(megabytes: megabytes)
        let store = try LibraryStore.create(at: volume.mount.appendingPathComponent("L"), name: "Volume", mode: "managed")
        let music = FileManager.default.temporaryDirectory.appendingPathComponent("music-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: music, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: music) }
        for index in 0..<60 {
            var data = Data(count: 1 << 20)
            data[0] = UInt8(index)
            try data.write(to: music.appendingPathComponent(String(format: "%02d.flac", index)))
        }
        let summary = try await store.importFiles(from: DirectoryBatchSequence(roots: [ImportRoot(url: music, sourceID: nil)], batchSize: 10),
                                                  to: ImportDestination(isManual: true), preparer: ImportTests.TestPreparer(managed: true))
        #expect(LibraryStoreError.isOutOfSpace(try #require(summary.stoppedBy)))
        #expect(summary.failed == 0 && summary.failures.isEmpty)
        #expect(megabytes == 40 ? summary.newTracks == 0 : (1..<60).contains(summary.newTracks))
        #expect(try store.trackCount() == summary.newTracks)
        #expect(LibraryStore.availableBytes(at: volume.mount) > 60 << 20 || megabytes == 40)
        #expect(try store.integrityProblems(full: true).isEmpty)
        try store.close()
    }

    @Test(.enabled(if: usesVolumes)) func aDiskPulledOutFailsCommandsAndKeepsWhatWasCommitted() async throws {
        let volume = try Volume(megabytes: 40), root = volume.mount.appendingPathComponent("L")
        let store = try LibraryStore.create(at: root, name: "Volume")
        for index in 0..<20 { _ = try await store.createPlaylist(name: "P\(index)") }
        try volume.detach()
        await #expect(throws: (any Error).self) { _ = try await store.createPlaylist(name: "Gone") }
        #expect(throws: LibraryOpenError.noLibrary(root)) { _ = try LibraryStore.open(at: root) }
        try? store.close()
        #expect(!FileManager.default.fileExists(atPath: root.path))

        try volume.attach()
        let back = try LibraryStore.open(at: root)
        #expect(try names(back) == Set((0..<20).map { "P\($0)" }))
        #expect(try back.integrityProblems(full: true).isEmpty)
        try back.close()
    }

    @Test(.enabled(if: usesVolumes)) func aReadOnlyDiskIsRefusedWithoutBeingCalledDamaged() async throws {
        let volume = try Volume(megabytes: 40), root = volume.mount.appendingPathComponent("L")
        let store = try LibraryStore.create(at: root, name: "Volume")
        _ = try await store.createPlaylist(name: "Kept")
        _ = try store.createBackup(named: "point")
        try store.close()
        try volume.detach()
        try volume.attach(readOnly: true)
        do {
            _ = try LibraryStore.open(at: root)
            Issue.record("Nothing can be written there")
        } catch {
            #expect(!LibraryStoreError.isDamage(error), "\(error)")
            print("read-only volume: \(error)")
        }
        try volume.detach()
        try volume.attach()
        let back = try LibraryStore.open(at: root)
        #expect(try names(back) == ["Kept"])
        try back.close()
    }
}
