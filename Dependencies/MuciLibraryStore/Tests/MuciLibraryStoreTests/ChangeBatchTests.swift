import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// design §8.2 rules on a real store: snapshot seq, subscribe-then-query,
/// merging, stale results, overflow folding, in-order delivery.
@Suite struct ChangeBatches {
    private func makeStore() throws -> (LibraryStore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("batches-\(UUID().uuidString)")
        return (try LibraryStore.create(at: root, name: "Batches"), root)
    }

    private static func insert(_ db: Database, _ store: LibraryStore, id: String, title: String, seq: Int64) throws {
        try db.execute(sql: "INSERT INTO media_asset (id, kind, original_file_name, byte_size) VALUES (?, 'file', ?, 0)", arguments: [id, title])
        try db.execute(sql: """
            INSERT INTO track (id, media_asset_id, title, artist_display, album_title, title_sort, duration_ms, availability, added_at, updated_seq, search_seq)
            VALUES (?, ?, ?, '', '', ?, 1000, 'available', 0, ?, ?)
            """, arguments: [id, id, title, store.collation.key(title), seq, seq])
    }

    private func addTracks(_ store: LibraryStore, _ hub: ChangeHub, _ titles: [String]) throws {
        for title in titles {
            let batch = try store.command { db, batch in
                let id = UUID().uuidString
                try Self.insert(db, store, id: id, title: title, seq: batch.seq)
                batch.tracksInserted.insert(id)
            }
            hub.publish(batch)
        }
    }

    private func settle(_ model: LiveQuery<[String]>, seq: Int64) async throws {
        for _ in 0..<500 {
            if await model.appliedSeq >= seq { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("model did not reach seq \(seq)")
    }

    @Test func noBatchIsMissedBetweenSubscribeAndFirstResult() async throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let hub = ChangeHub(after: try store.changeSeq())
        try addTracks(store, hub, ["Alpha", "Beta"])
        let gate = AsyncGate()
        let model = LiveQuery<[String]>(store: store, hub: hub, dependency: ChangeDependency(membership: .all, orderedBy: .title, rows: true),
                                        query: { try $0.trackIDs(scope: .all, sort: .title) },
                                        resultDelay: { number in if number == 1 { await gate.wait() } })
        let started = Task { await model.start() }
        // Writes land while the first result is held back.
        try await Task.sleep(for: .milliseconds(30))
        try addTracks(store, hub, ["Gamma", "Delta", "Epsilon"])
        await gate.open()
        await started.value
        try await settle(model, seq: try store.changeSeq())
        let fresh = try store.trackIDs(scope: .all, sort: .title)
        #expect(await model.value == fresh.value)
        // One first query plus one merged requery, not one per batch.
        #expect(await model.listQueries <= 2)
        await model.stop()
    }

    @Test func olderResultNeverOverwritesNewer() async throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = LiveQuery<[String]>(store: store, hub: ChangeHub(after: 0), dependency: ChangeDependency(membership: .all),
                                        query: { _ in Snapshot(value: [], seq: 0) })
        await model.applyExternal(Snapshot(value: ["new"], seq: 10))
        await model.applyExternal(Snapshot(value: ["old"], seq: 9))
        #expect(await model.value == ["new"])
        #expect(await model.discardedResults == 1)
    }

    @Test func statsBatchesRefetchOnlyStatsOrderedLists() async throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let hub = ChangeHub(after: try store.changeSeq())
        try addTracks(store, hub, ["One", "Two"])
        let byTitle = LiveQuery<[String]>(store: store, hub: hub, dependency: ChangeDependency(membership: .all, orderedBy: .title, rows: true),
                                          query: { try $0.trackIDs(scope: .all, sort: .title) })
        let byPlays = LiveQuery<[String]>(store: store, hub: hub, dependency: ChangeDependency(membership: .all, orderedBy: .playCount),
                                          query: { try $0.trackIDs(scope: .all, sort: .playCount, ascending: false) })
        await byTitle.start(); await byPlays.start()
        let target = try #require(await byTitle.value?.last)
        let batch = try store.command { db, batch in
            try db.execute(sql: "INSERT INTO track_stats (track_id, play_count) VALUES (?, 5)", arguments: [target])
            batch.stats.insert(target)
        }
        hub.publish(batch)
        try await settle(byPlays, seq: batch.seq)
        try await Task.sleep(for: .milliseconds(30))
        #expect(await byTitle.listQueries == 1)
        #expect(await byPlays.listQueries == 2)
        #expect(await byPlays.value?.first == target)
        await byTitle.stop(); await byPlays.stop()
    }

    @Test func laggingSubscriberFoldsIntoOneOverflow() async throws {
        let hub = ChangeHub(after: 0)
        let subscription = hub.subscribe(capacity: 64)
        for seq in 1...10_000 { hub.publish(LibraryChangeBatch(seq: Int64(seq))) }
        #expect(subscription.maxQueued <= 64)
        #expect(await subscription.next() == .overflow(seq: 10_000))
        hub.publish(LibraryChangeBatch(seq: 10_001))
        #expect(await subscription.next()?.seq == 10_001)
    }

    @Test func racingPublishesAreDeliveredInSeqOrder() async throws {
        let hub = ChangeHub(after: 0)
        let subscription = hub.subscribe()
        hub.publish(LibraryChangeBatch(seq: 2))
        hub.publish(LibraryChangeBatch(seq: 3))
        hub.publish(LibraryChangeBatch(seq: 1))
        var seen: [Int64] = []
        for _ in 0..<3 { seen.append(await subscription.next()?.seq ?? -1) }
        #expect(seen == [1, 2, 3])
    }

    @Test func concurrentWritersEndConsistent() async throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let hub = ChangeHub(after: try store.changeSeq())
        let model = LiveQuery<[String]>(store: store, hub: hub, dependency: ChangeDependency(membership: .all, orderedBy: .title),
                                        query: { try $0.trackIDs(scope: .all, sort: .title) })
        await model.start()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for writer in 0..<4 {
                group.addTask { try self.addTracks(store, hub, (0..<250).map { "W\(writer) #\($0)" }) }
            }
            try await group.waitForAll()
        }
        let last = try store.changeSeq()
        try await settle(model, seq: last)
        #expect(await model.value == (try store.trackIDs(scope: .all, sort: .title)).value)
        #expect(await model.value?.count == 1000)
        #expect(await model.maxQueued <= 64)
        await model.stop()
    }
}

/// One-shot gate for holding a step in a test.
actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}
