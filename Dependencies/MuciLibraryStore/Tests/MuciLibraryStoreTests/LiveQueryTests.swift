import Foundation
import Testing
@testable import MuciLibraryStore

/// Collects what a live query delivers, in order.
actor UpdateLog<Value: Sendable> {
    private(set) var updates: [LiveQueryUpdate<Value>] = []
    func append(_ update: LiveQueryUpdate<Value>) { updates.append(update) }

    var values: [Value] {
        updates.compactMap { if case .value(let value) = $0.content { value } else { nil } }
    }
    var rowSets: [Set<String>] {
        updates.compactMap { if case .rows(let ids) = $0.content { ids } else { nil } }
    }
    var failures: Int {
        updates.filter { if case .failed = $0.content { true } else { false } }.count
    }
}

/// §8.2 page-model rules on the store's own batches, plus the row cache.
@Suite struct LiveQueryTests {
    typealias Fixture = CommandTests.Fixture

    func settle(_ condition: @Sendable () async -> Bool) async throws {
        for _ in 0..<400 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("condition not reached")
    }

    @Test func statsChangeOnlyInvalidatesRowsOfATitleList() async throws {
        let f = try Fixture()
        let a = try await f.track("Alpha")
        try await f.track("Beta")
        let log = UpdateLog<[String]>()
        let query = LiveQuery<[String]>(store: f.store, generation: 7,
                                        dependency: ChangeDependency(membership: .all, orderedBy: .title, rows: true, stats: true),
                                        query: { try $0.trackIDs(scope: .all, sort: .title) },
                                        deliver: { await log.append($0) })
        await query.start()
        try await f.store.setLike([a], .liked)
        try await settle { await log.rowSets == [[a]] }
        #expect(await query.listQueries == 1)
        #expect(await log.updates.allSatisfy { $0.generation == 7 })
        await query.stop()
    }

    /// A retitled song moves in a title list: the list is fetched again
    /// and its cached row is dropped, so it does not keep the old title.
    @Test func retitleRequeriesAndInvalidatesTheRow() async throws {
        let f = try Fixture()
        let a = try await f.track("Alpha")
        try await f.track("Beta")
        let log = UpdateLog<[String]>()
        let query = LiveQuery<[String]>(store: f.store,
                                        dependency: ChangeDependency(membership: .all, orderedBy: .title, rows: true),
                                        query: { try $0.trackIDs(scope: .all, sort: .title) },
                                        deliver: { await log.append($0) })
        await query.start()
        var edit = TrackEdit()
        edit.values[.title] = .text("Zulu")
        try await f.store.applyTrackEdit([a], edit)
        try await settle { await log.values.last?.last == a }
        #expect(await log.rowSets == [[a]])
        #expect(await query.listQueries == 2)
        await query.stop()
    }

    @Test func membershipChangeRequeriesOnceAndStopEndsDelivery() async throws {
        let f = try Fixture()
        try await f.track("Alpha")
        let log = UpdateLog<[String]>()
        let query = LiveQuery<[String]>(store: f.store, dependency: ChangeDependency(membership: .all, orderedBy: .title),
                                        query: { try $0.trackIDs(scope: .all, sort: .title) },
                                        deliver: { await log.append($0) })
        await query.start()
        let b = try await f.track("Beta")
        try await settle { await log.values.last?.contains(b) == true }
        await query.stop()
        try await f.track("Gamma")
        try await Task.sleep(for: .milliseconds(50))
        #expect(await log.values.last?.count == 2)
    }

    @Test func debounceFoldsABurstIntoOneQuery() async throws {
        let f = try Fixture()
        let query = LiveQuery<Int>(store: f.store, debounce: .milliseconds(80),
                                   classify: { $0.tracksInserted.isEmpty && $0.tracksUpdated.isEmpty ? .none : .all },
                                   query: { try $0.counts(scope: .all).map(\.count) })
        await query.start()
        for n in 0..<5 { try await f.track("T\(n)") }
        try await settle { await query.value == 5 }
        #expect(await query.listQueries <= 3)
        await query.stop()
    }

    @Test func failureIsDeliveredAndRefreshRecovers() async throws {
        let f = try Fixture()
        let broken = Flag()
        let log = UpdateLog<Int>()
        let query = LiveQuery<Int>(store: f.store, classify: { _ in .none },
                                   query: { store in
                                       if broken.isSet { throw CommandError.invalid("broken") }
                                       return try store.counts(scope: .all).map(\.count)
                                   },
                                   deliver: { await log.append($0) })
        broken.set(true)
        await query.start()
        #expect(await log.failures == 1)
        broken.set(false)
        await query.refresh()
        #expect(await query.value == 0)
    }

    // MARK: Row cache

    struct Item: Identifiable, Sendable, Equatable { var id: String; var text: String }

    @Test func rowCacheFetchesOnlyMissingAndRejectsStaleResults() {
        var cache = RowCache<Item>(capacity: 4)
        #expect(cache.request(["a", "b"]) == ["a", "b"])
        #expect(cache.request(["a", "b", "c"]) == ["c"])          // a, b in flight
        // b changes at seq 5 while its fetch (read at seq 4) runs.
        cache.invalidate(["b"], seq: 5)
        let result = cache.store(Snapshot(value: [Item(id: "a", text: "A"), Item(id: "b", text: "old")], seq: 4), requested: ["a", "b"])
        #expect(result.stored == ["a"] && result.stale == ["b"])
        #expect(cache.row("b") == nil)
        #expect(cache.request(["b"]) == ["b"])
        cache.store(Snapshot(value: [Item(id: "b", text: "new")], seq: 5), requested: ["b"])
        #expect(cache.row("b")?.text == "new")
        // An invalidation older than the cached copy keeps it.
        cache.invalidate(["b"], seq: 5)
        #expect(cache.row("b") != nil)
        cache.invalidate(["b"], seq: 6)
        #expect(cache.row("b") == nil)
    }

    @Test func rowCacheEvictsLeastRecentlyRequested() {
        var cache = RowCache<Item>(capacity: 4)
        for id in ["a", "b", "c", "d"] {
            _ = cache.request([id])
            cache.store(Snapshot(value: [Item(id: id, text: id)], seq: 1), requested: [id])
        }
        _ = cache.request(["a"])                                   // a is recent again
        _ = cache.request(["e"])
        let result = cache.store(Snapshot(value: [Item(id: "e", text: "e")], seq: 1), requested: ["e"])
        #expect(result.stored == ["e"])
        #expect(cache.count == 3)
        #expect(cache.row("a") != nil && cache.row("e") != nil)
        #expect(cache.row("b") == nil && cache.row("c") == nil)
        // Cleared while a fetch runs: its result is ignored.
        _ = cache.request(["z"])
        cache.removeAll()
        #expect(cache.store(Snapshot(value: [Item(id: "z", text: "z")], seq: 1), requested: ["z"]).stored.isEmpty)
        #expect(cache.count == 0)
    }

    @Test func rowSnapshotsCarryTheirSequence() async throws {
        let f = try Fixture()
        let id = try await f.track("Alpha")
        let before = try f.store.trackRowsSnapshot([id])
        try await f.store.setLike([id], .liked)
        let after = try f.store.trackRowsSnapshot([id])
        #expect(after.seq > before.seq)
        #expect(after.value.first?.likeState == "liked")
    }
}

/// Thread-safe flag for test closures.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ newValue: Bool) { lock.lock(); value = newValue; lock.unlock() }
}

extension Snapshot {
    func map<T: Sendable>(_ transform: (Value) -> T) -> Snapshot<T> { Snapshot<T>(value: transform(value), seq: seq) }
}
