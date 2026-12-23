import Foundation

/// What a change batch means for one live query.
public enum Invalidation: Sendable, Equatable {
    case none
    /// Only these rows' shown content changed; the query result stands.
    case rows(Set<String>)
    /// The query result must be fetched again.
    case all
    /// The query result must be fetched again, and these rows' shown
    /// content changed too: a row cache drops them (a retitled song moves
    /// in a list sorted by title, and its row must not keep the old title).
    case allAndRows(Set<String>)
}

/// One thing a live query hands to its owner, stamped with the snapshot
/// sequence and the session generation it belongs to (§8.2 rule 4, §11.4).
public struct LiveQueryUpdate<Value: Sendable>: Sendable {
    public enum Content: Sendable {
        case value(Value)
        /// Rows changed at `seq`; a row cache drops older copies.
        case rows(Set<String>)
        case failed(String)
    }

    public let content: Content
    public let seq: Int64
    public let generation: UInt64
}

/// A query kept current by change batches (design §8.2 rules 1–6). Not tied
/// to SwiftUI: the app's page models own one and apply what it delivers on
/// the main actor.
///
/// 1. Results carry the `change_seq` of their read transaction.
/// 2. It subscribes before the first query; batches already inside the
///    applied snapshot are ignored.
/// 3. Batches arriving while a query runs only raise the pending sequence;
///    one requery covers all of them.
/// 4. An older result never replaces a newer one; updates carry the
///    session generation so the owner drops a previous session's.
/// 5. A lagging subscription arrives as one overflow: one full requery.
/// 6. `stop()` ends the subscription; nothing is delivered afterwards.
public actor LiveQuery<Value: Sendable> {
    public nonisolated let generation: UInt64
    public private(set) var value: Value?
    public private(set) var appliedSeq: Int64 = -1
    public private(set) var listQueries = 0
    public private(set) var rowInvalidations = 0
    public private(set) var discardedResults = 0
    public private(set) var failures = 0

    private let store: LibraryStore
    private let hub: ChangeHub
    private let capacity: Int
    private let debounce: Duration
    private let classify: @Sendable (LibraryChangeBatch) -> Invalidation
    private let query: @Sendable (LibraryStore) throws -> Snapshot<Value>
    private let deliver: @Sendable (LiveQueryUpdate<Value>) async -> Void
    private let resultDelay: @Sendable (Int) async -> Void
    private var subscription: ChangeSubscription?
    private var listener: Task<Void, Never>?
    private var querying = false
    private var pendingSeq: Int64 = -1
    private var forced = false
    private var stopped = false

    /// - Parameters:
    ///   - hub: defaults to the store's own batches.
    ///   - debounce: wait before each query so a burst of batches costs one
    ///     query (aggregates such as settings counts, §8.2 table).
    ///   - resultDelay: test hook run before a result is applied.
    public init(store: LibraryStore, hub: ChangeHub? = nil, generation: UInt64 = 0, capacity: Int = 64,
                debounce: Duration = .zero,
                classify: @escaping @Sendable (LibraryChangeBatch) -> Invalidation,
                query: @escaping @Sendable (LibraryStore) throws -> Snapshot<Value>,
                deliver: @escaping @Sendable (LiveQueryUpdate<Value>) async -> Void = { _ in },
                resultDelay: @escaping @Sendable (Int) async -> Void = { _ in }) {
        self.store = store
        self.hub = hub ?? store.changes
        self.generation = generation
        self.capacity = capacity
        self.debounce = debounce
        self.classify = classify
        self.query = query
        self.deliver = deliver
        self.resultDelay = resultDelay
    }

    public init(store: LibraryStore, hub: ChangeHub? = nil, generation: UInt64 = 0, dependency: ChangeDependency,
                debounce: Duration = .zero,
                query: @escaping @Sendable (LibraryStore) throws -> Snapshot<Value>,
                deliver: @escaping @Sendable (LiveQueryUpdate<Value>) async -> Void = { _ in },
                resultDelay: @escaping @Sendable (Int) async -> Void = { _ in }) {
        self.init(store: store, hub: hub, generation: generation, debounce: debounce,
                  classify: { dependency.invalidation(by: $0) }, query: query, deliver: deliver, resultDelay: resultDelay)
    }

    /// Subscribes, then runs the first query (rule 2).
    public func start() async {
        guard subscription == nil, !stopped else { return }
        let subscription = hub.subscribe(capacity: capacity)
        self.subscription = subscription
        listener = Task { [weak self] in
            while let event = await subscription.next() {
                await self?.handle(event)
            }
        }
        await refetch()
    }

    public func stop() {
        stopped = true
        if let subscription { hub.unsubscribe(subscription) }
        listener?.cancel()
    }

    /// Fetch again regardless of batches (a retry after a failure).
    public func refresh() async {
        forced = true
        if !querying { await refetch() }
    }

    public var maxQueued: Int { subscription?.maxQueued ?? 0 }
    public var overflows: Int { subscription?.overflows ?? 0 }

    private func handle(_ event: ChangeEvent) async {
        guard !stopped else { return }
        switch event {
        case .overflow(let seq):
            guard seq > appliedSeq else { return }
            await requestQuery(seq)
        case .batch(let batch):
            switch classify(batch) {
            case .none:
                break
            case .rows(let ids):
                // Not judged against the list's sequence: rows are read
                // separately and carry their own (the cache compares).
                rowInvalidations += 1
                await deliver(LiveQueryUpdate(content: .rows(ids), seq: batch.seq, generation: generation))
            case .all:
                guard batch.seq > appliedSeq else { return }
                await requestQuery(batch.seq)
            case .allAndRows(let ids):
                rowInvalidations += 1
                await deliver(LiveQueryUpdate(content: .rows(ids), seq: batch.seq, generation: generation))
                guard batch.seq > appliedSeq else { return }
                await requestQuery(batch.seq)
            }
        }
    }

    private func requestQuery(_ seq: Int64) async {
        pendingSeq = max(pendingSeq, seq)
        if !querying { await refetch() }
    }

    private func refetch() async {
        querying = true
        defer { querying = false }
        var previousSeq: Int64?
        repeat {
            forced = false
            // The first result shows at once; later bursts wait and merge.
            if debounce > .zero, appliedSeq >= 0 { try? await Task.sleep(for: debounce) }
            guard !stopped else { return }
            listQueries += 1
            let number = listQueries
            let result: Snapshot<Value>
            do {
                result = try await store.reading(query)
            } catch {
                failures += 1
                await deliver(LiveQueryUpdate(content: .failed(String(describing: error)), seq: appliedSeq, generation: generation))
                return
            }
            await resultDelay(number)
            guard !stopped else { return }
            await apply(result)
            // A batch seen on another hub than the database's own (tests)
            // can claim a sequence no read reaches: stop when reads stop
            // advancing instead of spinning.
            if let previousSeq, result.seq <= previousSeq { break }
            previousSeq = result.seq
        } while pendingSeq > appliedSeq || forced
    }

    /// Rule 4.
    private func apply(_ result: Snapshot<Value>) async {
        guard result.seq >= appliedSeq else { discardedResults += 1; return }
        value = result.value
        appliedSeq = result.seq
        await deliver(LiveQueryUpdate(content: .value(result.value), seq: result.seq, generation: generation))
    }

    /// Test entry for out-of-order results arriving from elsewhere.
    public func applyExternal(_ result: Snapshot<Value>) async { await apply(result) }
}
