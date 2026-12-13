import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

private func temporaryLibrary() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("MuciLibraryStore-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Suite struct SQLiteFeatures {
    /// design §22: features the schema and search rely on.
    @Test func systemSQLiteHasRequiredFeatures() throws {
        let queue = try DatabaseQueue()
        try queue.write { db throws in
            let version = try String.fetchOne(db, sql: "SELECT sqlite_version()") ?? ""
            print("system SQLite \(version)")
            try db.execute(sql: "CREATE TABLE t (a TEXT NOT NULL, b ANY) STRICT")
            let returned = try Int.fetchOne(db, sql: "INSERT INTO t (a, b) VALUES ('x', 1) RETURNING rowid")
            #expect(returned == 1)
            try db.execute(sql: "CREATE VIRTUAL TABLE f USING fts5(title, tokenize = 'trigram remove_diacritics 1')")
            try db.execute(sql: "INSERT INTO f (title) VALUES ('周杰伦 稻香'), ('Café del Mar')")
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM f WHERE f MATCH '杰伦稻'") == 0)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM f WHERE f MATCH '周杰伦'") == 1)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM f WHERE f MATCH 'cafe'") == 1)
            #expect(try Int.fetchOne(db, sql: "SELECT json_extract('{\"k\":3}', '$.k')") == 3)
        }
    }
}

@Suite(.serialized) struct StreamingImport {
    @Test func importsVirtualFilesInBatchesAndDedupes() async throws {
        let root = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore.create(at: root, name: "T")
        let source = try await store.addSource(SourceInput(kind: .directory, displayName: "S", bookmark: nil, path: "/virtual"))
        let counter = Counter()
        let summary = try await store.importFiles(
            from: VirtualBatchSequence(count: 1_000, batchSize: 100, sourceID: source), to: ImportDestination(isManual: true),
            preparer: ReaderImportPreparer(SyntheticMetadataReader()), onBatchCommitted: { _ in counter.increment() })
        #expect(summary.imported == 1_000)
        #expect(summary.batches == 10)
        #expect(counter.value == 10)
        #expect(try store.trackCount() == 1_000)
        #expect(try store.changeSeq() == 11)
        // 100 albums share artwork: 100 files on disk, 1,000 links.
        let artworkFiles = FileManager.default.enumerator(at: root.appendingPathComponent("Artwork"), includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "jpg" }.count
        #expect(artworkFiles == 100)
        let counts = try await store.pool.read { db in
            (
                try Int.fetchOne(db, sql: "SELECT count(*) FROM resource WHERE kind = 'image'"),
                try Int.fetchOne(db, sql: "SELECT count(*) FROM resource_link WHERE role = 'artwork' AND origin = 'embedded' AND selected_by = 'auto'"),
                try Int.fetchOne(db, sql: "SELECT count(*) FROM background_job_item WHERE state = 'succeeded'")
            )
        }
        #expect(counts.0 == 100)
        #expect(counts.1 == 1_000)
        #expect(counts.2 == 1_000)

        // Importing the same files again only records duplicates.
        let again = try await store.importFiles(
            from: VirtualBatchSequence(count: 1_000, batchSize: 100, sourceID: source), to: ImportDestination(isManual: true),
            preparer: ReaderImportPreparer(SyntheticMetadataReader()))
        #expect(again.imported == 0)
        #expect(again.duplicates == 1_000)
        #expect(try store.trackCount() == 1_000)
        #expect(try store.changeSeq() == 11, "a re-import without changes must not advance change_seq")
    }

    /// design §9.5 acceptance: memory growth during import does not depend on
    /// the number of files. Footprint after 20,000 virtual files must stay
    /// within a small margin of the footprint after the first 2,000.
    @Test func footprintIsFlatAcross20kVirtualFiles() async throws {
        let root = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore.create(at: root, name: "T")
        let source = try await store.addSource(SourceInput(kind: .directory, displayName: "S", bookmark: nil, path: "/virtual"))
        let samples = Samples()
        let summary = try await store.importFiles(
            from: VirtualBatchSequence(count: 20_000, batchSize: 100, sourceID: source), to: ImportDestination(isManual: true),
            preparer: ReaderImportPreparer(SyntheticMetadataReader()), onBatchCommitted: { batch in
            samples.record(batch: batch.summary.batches, footprint: Footprint.current(), at: Date())
        })
        #expect(summary.imported == 20_000)
        let values = samples.values
        let base = values.first { $0.batch >= 20 }!.footprint
        let peak = values.max { $0.footprint < $1.footprint }!.footprint
        let growth = Footprint.megabytes(peak) - Footprint.megabytes(base)
        print(String(format: "footprint after 2k: %.1f MB, max after: %.1f MB, growth %.1f MB",
                     Footprint.megabytes(base), Footprint.megabytes(peak), growth))
        #expect(growth < 40, "footprint grew \(growth) MB between 2k and 20k files")

        // Linear time (design §22). Per-batch cost steps up once after the
        // first few thousand rows (B-trees leave their small phase; measured
        // flat from 5K to 40K files, unchanged with an 8x page cache), so
        // the reference window starts at 5K. A per-batch scan of all rows
        // would make 18K–20K about 3x slower than 5K–7K.
        // Median batch time: other suites run in parallel, and a burst of
        // their work inside one window must not read as a slower import.
        func median(_ range: Range<Int>) -> TimeInterval {
            let times = range.dropFirst().map { values[$0].at.timeIntervalSince(values[$0 - 1].at) }.sorted()
            return times[times.count / 2]
        }
        let early = median(50..<70)
        let late = median((values.count - 20)..<values.count)
        print(String(format: "median batch at 5K %.1f ms, at 18K %.1f ms", early * 1000, late * 1000))
        #expect(late < early * 2.0, "late batches \(late) s vs early \(early) s")
    }

    @Test func byteBudgetLetsOversizedRequestRunAlone() async {
        let budget = ByteBudget(capacity: 10)
        await budget.acquire(25) // larger than capacity: runs alone
        let waiter = Task { await budget.acquire(1); return true }
        try? await Task.sleep(for: .milliseconds(50))
        await budget.release(25)
        #expect(await waiter.value)
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

final class Samples: @unchecked Sendable {
    struct Sample { var batch: Int; var footprint: UInt64; var at: Date }
    private let lock = NSLock()
    private var storage: [Sample] = []
    func record(batch: Int, footprint: UInt64, at: Date) { lock.lock(); storage.append(.init(batch: batch, footprint: footprint, at: at)); lock.unlock() }
    var values: [Sample] { lock.lock(); defer { lock.unlock() }; return storage }
}
