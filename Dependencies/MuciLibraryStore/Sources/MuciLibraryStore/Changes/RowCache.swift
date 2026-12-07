import Foundation

/// Rows for the visible part of a list (design §8.1 B, §8.2): a page holds
/// an ID list and only the rows it has shown recently, never every track.
///
/// Each row keeps the sequence it was read at. An invalidation at `seq`
/// drops older copies; a fetch that started before an invalidation of the
/// same row is not stored, so a late result never brings stale content back.
/// Pure value type: the owner (a main-actor page model) decides when to
/// fetch and applies results.
public struct RowCache<Row: Identifiable & Sendable>: Sendable where Row.ID == String {
    private struct Entry: Sendable {
        var row: Row
        var seq: Int64
        var lastUse: UInt64
    }

    public let capacity: Int
    private var entries: [String: Entry] = [:]
    /// Rows being fetched, with the lowest sequence their result may have.
    private var pending: [String: Int64] = [:]
    private var clock: UInt64 = 0

    public init(capacity: Int = 1_000) {
        self.capacity = max(capacity, 1)
    }

    public var count: Int { entries.count }
    public var pendingCount: Int { pending.count }

    public func row(_ id: String) -> Row? { entries[id]?.row }

    /// Marks `ids` (the visible window) as in use and returns the ones to
    /// fetch: neither cached nor already being fetched.
    public mutating func request(_ ids: some Collection<String>) -> [String] {
        clock += 1
        var missing: [String] = []
        for id in ids {
            if entries[id] != nil {
                entries[id]!.lastUse = clock
            } else if pending[id] == nil {
                pending[id] = -1
                missing.append(id)
            }
        }
        return missing
    }

    public struct StoreResult: Sendable, Equatable {
        /// Rows now in the cache with new content.
        public var stored: Set<String> = []
        /// Requested rows the result was too old for; request them again.
        public var stale: [String] = []
        /// Requested rows the database no longer has.
        public var missing: [String] = []
    }

    /// Applies a fetch for `requested`.
    @discardableResult
    public mutating func store(_ snapshot: Snapshot<[Row]>, requested: [String]) -> StoreResult {
        var result = StoreResult()
        let byID = Dictionary(snapshot.value.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for id in requested {
            // Not pending: cleared by `removeAll` while the fetch ran.
            guard let minimum = pending.removeValue(forKey: id) else { continue }
            guard snapshot.seq >= minimum else { result.stale.append(id); continue }
            guard let row = byID[id] else { result.missing.append(id); continue }
            if let existing = entries[id], existing.seq > snapshot.seq { continue }
            entries[id] = Entry(row: row, seq: snapshot.seq, lastUse: clock)
            result.stored.insert(id)
        }
        evictIfNeeded()
        return result
    }

    /// Rows changed at `seq`: older copies go; fetches in flight must
    /// return at least `seq` to count.
    public mutating func invalidate(_ ids: Set<String>, seq: Int64) {
        for id in ids {
            if let entry = entries[id], entry.seq < seq { entries[id] = nil }
            if let minimum = pending[id] { pending[id] = max(minimum, seq) }
        }
    }

    /// A new list (another library, scope or sort): forget everything;
    /// results of fetches still running are ignored.
    public mutating func removeAll() {
        entries.removeAll()
        pending.removeAll()
    }

    /// Least recently requested rows go first, down to three quarters of
    /// the capacity so eviction does not run on every store.
    private mutating func evictIfNeeded() {
        guard entries.count > capacity else { return }
        let keep = capacity * 3 / 4
        let victims = entries.sorted { $0.value.lastUse < $1.value.lastUse }.prefix(entries.count - keep)
        for (id, _) in victims { entries[id] = nil }
    }
}
