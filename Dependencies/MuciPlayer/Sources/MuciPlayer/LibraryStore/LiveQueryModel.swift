//
//  LiveQueryModel.swift
//  kmgccc_player
//
//  Main-actor page models over `LiveQuery` and `RowCache` (design §8.2,
//  §8.3). Queries run on the store's read queue; the main thread only
//  assigns results. Updates from another session generation are dropped.
//

import Foundation
import MuciLibraryStore
import Observation

/// One live query result for a view.
@MainActor
@Observable
public final class LiveQueryModel<Value: Sendable> {
    public private(set) var value: Value?
    public private(set) var seq: Int64 = -1
    public private(set) var failure: String?

    /// Rows changed at a sequence; a row cache owner listens here.
    @ObservationIgnored var onRowsChanged: ((Set<String>, Int64) -> Void)?
    /// A new value arrived; a page that follows it with other queries listens here.
    @ObservationIgnored var onValueChanged: (() -> Void)?
    @ObservationIgnored private var query: LiveQuery<Value>?
    @ObservationIgnored private weak var session: StoreLibrarySession?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var runToken: UInt64 = 0

    public init() {}

    public func start(session: StoreLibrarySession, dependency: ChangeDependency, debounce: Duration = .zero,
               query body: @escaping @Sendable (LibraryStore) throws -> Snapshot<Value>) {
        start(session: session, debounce: debounce, classify: { dependency.invalidation(by: $0) }, query: body)
    }

    func start(session: StoreLibrarySession, debounce: Duration = .zero,
               classify: @escaping @Sendable (LibraryChangeBatch) -> Invalidation,
               query body: @escaping @Sendable (LibraryStore) throws -> Snapshot<Value>) {
        let keepsValue = self.session === session && generation == session.generation
        runToken &+= 1
        if let previous = query {
            self.query = nil
            self.session?.unregister(previous)
            Task { await previous.stop() }
        }
        guard let store = session.store, session.isOpen else {
            self.session = nil
            value = nil
            seq = -1
            failure = StoreLibrarySessionError.closed.localizedDescription
            return
        }
        self.session = session
        generation = session.generation
        if !keepsValue { value = nil }
        seq = -1
        failure = nil
        let token = runToken
        let live = LiveQuery<Value>(store: store, generation: session.generation, debounce: debounce, classify: classify, query: body,
                                    deliver: { [weak self] update in await self?.apply(update, token: token) })
        query = live
        session.register(live)
        Task { await live.start() }
    }

    /// Ends the query and forgets its value: a page that stops showing it
    /// must not see the last one again.
    public func stop() {
        runToken &+= 1
        value = nil
        seq = -1
        failure = nil
        guard let query else { return }
        self.query = nil
        session?.unregister(query)
        Task { await query.stop() }
    }

    public func refresh() {
        guard let query else { return }
        Task { await query.refresh() }
    }

    private func apply(_ update: LiveQueryUpdate<Value>, token: UInt64) {
        guard token == runToken, let session, session.isOpen,
              update.generation == generation, update.generation == session.generation else { return }
        switch update.content {
        case .value(let newValue):
            guard update.seq >= seq else { return }
            value = newValue
            seq = update.seq
            failure = nil
            onValueChanged?()
        case .rows(let ids):
            onRowsChanged?(ids, update.seq)
        case .failed(let message):
            failure = message
        }
    }
}

/// An ordered track list: the ID list stays current, rows are fetched for
/// the visible window only and kept in a bounded cache (§8.1 B and I).
@MainActor
@Observable
public final class TrackListPageModel {
    public let ids = LiveQueryModel<[String]>()
    /// Bumped whenever cached rows arrive or are dropped; views showing rows
    /// observe this instead of the cache.
    public private(set) var rowsRevision = 0
    @ObservationIgnored private var rows = RowCache<TrackRow>(capacity: 1_200)

    @ObservationIgnored private weak var session: StoreLibrarySession?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var scope: TrackScope?
    @ObservationIgnored private var wanted: [String] = []
    @ObservationIgnored private var flushScheduled = false
    private static let fetchChunk = 200

    init() {}

    func start(session: StoreLibrarySession, scope: TrackScope, order: TrackOrder) {
        let keepsRows = self.session === session && generation == session.generation && self.scope == scope
        self.session = session
        self.scope = scope
        generation = session.generation
        if !keepsRows {
            rows.removeAll()
            rowsRevision += 1
            wanted.removeAll()
            ids.stop()
        }
        ids.onRowsChanged = { [weak self] changed, seq in
            guard let self else { return }
            self.rows.invalidate(changed, seq: seq)
            self.rowsRevision += 1
        }
        ids.start(session: session,
                  dependency: ChangeDependency(membership: scope, orderedBy: order.sort, rows: true,
                                               stats: order.sort == .playCount || order.sort == .preference)) { store in
            try store.trackIDs(scope: scope, sort: order.sort, ascending: order.ascending)
        }
    }

    func stop() {
        ids.stop()
        ids.onRowsChanged = nil
        scope = nil
    }

    public func row(_ id: String) -> TrackRow? { rows.row(id) }

    /// Called for the rows a view is about to show; requests in the same
    /// main-actor turn are fetched together.
    func ensureRows(_ visible: some Collection<String>) {
        wanted.append(contentsOf: visible)
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { @MainActor [weak self] in
            await Task.yield()
            self?.flush()
        }
    }

    private func flush() {
        flushScheduled = false
        let requested = rows.request(wanted)
        wanted.removeAll()
        guard !requested.isEmpty, let session else { return }
        for start in stride(from: 0, to: requested.count, by: Self.fetchChunk) {
            let chunk = Array(requested[start..<min(requested.count, start + Self.fetchChunk)])
            let generation = self.generation
            Task { @MainActor [weak self] in
                guard let snapshot = try? await session.read({ try $0.trackRowsSnapshot(chunk) }) else { return }
                guard let self, session.isOpen, session.generation == generation, self.generation == generation else { return }
                let result = self.rows.store(snapshot, requested: chunk)
                if !result.stored.isEmpty { self.rowsRevision += 1 }
                if !result.stale.isEmpty { self.ensureRows(result.stale) }
            }
        }
    }
}
