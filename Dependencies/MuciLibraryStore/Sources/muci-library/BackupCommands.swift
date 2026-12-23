import Foundation
import GRDB
import MuciLibraryStore

/// proto-query backup <library dir>: §9.6 durable commits and §15 backups.
func backupBench(_ root: URL) throws {
    let store = try LibraryStore(rootURL: root)
    var peak = Footprint.current()
    func ms(_ start: Date) -> Double { Date().timeIntervalSince(start) * 1000 }
    func pct(_ values: [Double], _ p: Double) -> Double { let s = values.sorted(); return s.isEmpty ? 0 : s[min(Int(Double(s.count) * p), s.count - 1)] }
    let dbURL = root.appendingPathComponent("Library.sqlite")
    func size(_ url: URL) -> Int64 { ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0 }
    // It writes to the library and clears its backups afterwards.
    guard LibraryStore.backups(at: root).isEmpty else {
        try store.close()
        print("this library has backups; measure a copy without them")
        exit(2)
    }
    try store.pool.write { db in try db.execute(sql: "INSERT OR REPLACE INTO library_setting (key, value) VALUES ('bench.counter', 0), ('bench.durable', 0)") }
    try store.pool.writeWithoutTransaction { db in _ = try db.checkpoint(.truncate) }
    print(String(format: "database %.1f MB", Double(size(dbURL)) / 1_048_576))

    // 1. Durable vs normal commits.
    var normal: [Double] = [], durable: [Double] = []
    for _ in 0..<40 {
        var start = Date()
        try store.pool.write { db in try db.execute(sql: "UPDATE library_setting SET value = value + 1 WHERE key = 'bench.durable'") }
        normal.append(ms(start))
        start = Date()
        _ = try store.durableWrite { db in try db.execute(sql: "UPDATE library_setting SET value = value + 1 WHERE key = 'bench.durable'") }
        durable.append(ms(start))
    }
    print(String(format: "commit NORMAL median %.2f ms p95 %.2f ms; FULL+fullfsync median %.2f ms p95 %.2f ms",
                 pct(normal, 0.5), pct(normal, 0.95), pct(durable, 0.5), pct(durable, 0.95)))

    // 2. Idle backup.
    let idle = try store.createBackup(named: "2026-12-06T00-00-00Z")
    print(String(format: "idle backup: %.1f MB, snapshot held %.0f ms, total %.0f ms", Double(idle.bytes) / 1_048_576, idle.snapshotMs, idle.totalMs))
    peak = max(peak, Footprint.current())

    // 3. Backup while a writer commits continuously.
    let base = try store.changeSeq()
    let stop = ManagedAtomicFlag()
    let latencies = LatencyBox()
    let writer = Thread {
        while !stop.isSet {
            let start = Date()
            _ = try? store.command { db, _ in try db.execute(sql: "UPDATE library_setting SET value = value + 1 WHERE key = 'bench.counter'") }
            latencies.add(Date().timeIntervalSince(start) * 1000)
            usleep(500)
        }
    }
    writer.start()
    usleep(100_000)
    let before = latencies.count
    let busy = try store.createBackup(named: "2026-12-06T00-00-01Z")
    let during = latencies.slice(from: before)
    usleep(100_000)
    stop.set()
    usleep(50_000)
    let backupQueue = try DatabaseQueue(path: busy.url.path, configuration: { var c = Configuration(); c.readonly = true; return c }())
    let counter = try backupQueue.read { db in try Int64.fetchOne(db, sql: "SELECT value FROM library_setting WHERE key = 'bench.counter'") ?? -1 }
    try backupQueue.close()
    print(String(format: "backup under writes: snapshot held %.0f ms, total %.0f ms; %d commits during it, latency median %.2f ms, max %.2f ms; backup seq %lld counter %lld (consistent: %@)",
                 busy.snapshotMs, busy.totalMs, during.count, pct(during, 0.5), during.max() ?? 0, busy.changeSeq, counter,
                 counter == busy.changeSeq - base ? "yes" : "NO"))
    let afterWrites = try store.changeSeq()

    // 5. Restore the busy backup into the open database.
    let restoreBackup = busy.url
    let restoredInfo = try LibraryStore.inspectBackup(restoreBackup)
    let restored = try store.restore(from: restoreBackup)
    let check = try store.pool.read { db in try String.fetchAll(db, sql: "PRAGMA quick_check") }
    print(String(format: "restore: %.0f ms (forced backup first %.0f ms); seq %lld → %lld (backup %lld); quick_check %@; WAL after %.1f MB; missing files %d",
                 restored.ms, restored.forced.totalMs, afterWrites, try store.changeSeq(), restoredInfo.changeSeq, check.joined(),
                 Double(size(URL(fileURLWithPath: dbURL.path + "-wal"))) / 1_048_576, try store.missingFiles().count))
    // 4. Retention.
    for i in 2..<8 { try store.createBackup(named: "2026-12-06T00-00-0\(i)Z") }
    let removed = try store.pruneBackups()
    let left = (try FileManager.default.contentsOfDirectory(atPath: store.backupsURL.path)).filter { $0.hasSuffix(".sqlite") }.sorted()
    print("retention: removed \(removed.sorted()), kept \(left.count): \(left.first ?? "")…\(left.last ?? "")")

    peak = max(peak, Footprint.current())
    print(String(format: "peak footprint %.1f MB", Footprint.megabytes(peak)))
    try? FileManager.default.removeItem(at: store.backupsURL)
    try store.pool.write { db in try db.execute(sql: "DELETE FROM library_setting WHERE key IN ('bench.counter', 'bench.durable')") }
}

/// proto-query restore-child <library dir> <backup>: target for kill -9 runs.
func restoreChild(_ root: URL, _ backup: URL) throws {
    let store = try LibraryStore(rootURL: root)
    print("restoring"); fflush(stdout)
    _ = try store.restore(from: backup)
    print("restored")
}

/// proto-query check <library dir>: integrity and seq after a kill.
func checkLibrary(_ root: URL) throws {
    let store = try LibraryStore(rootURL: root)
    let check = try store.pool.read { db in try String.fetchAll(db, sql: "PRAGMA integrity_check") }
    print("integrity \(check.joined(separator: ",")) seq \(try store.changeSeq()) tracks \(try store.trackCount())")
}

final class LatencyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []
    func add(_ value: Double) { lock.lock(); values.append(value); lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return values.count }
    func slice(from index: Int) -> [Double] { lock.lock(); defer { lock.unlock() }; return Array(values[min(index, values.count)...]) }
}

/// proto-query mkbackup <dir> <name> | bump <dir> <n>: kill-test helpers.
func makeBackup(_ root: URL, _ name: String) throws {
    let info = try LibraryStore(rootURL: root).createBackup(named: name)
    print("backup seq \(info.changeSeq)")
}

func bump(_ root: URL, _ count: Int) throws {
    let store = try LibraryStore(rootURL: root)
    for _ in 0..<count { _ = try store.command { db, _ in try db.execute(sql: "INSERT OR REPLACE INTO library_setting (key, value) VALUES ('bench.bump', random())") } }
    print("seq \(try store.changeSeq())")
}
