import Foundation
import GRDB

/// design §8.2: the one observation mechanism. Every committed write
/// transaction that advances `change_seq` produces exactly one batch.
public struct LibraryChangeBatch: Sendable, Equatable {
    public enum FieldGroup: Sendable, Hashable {
        /// Title / artist / album text shown in rows.
        case display
        /// Sort keys or anything that moves a track within an ordered list.
        case order
        /// Album or artist membership.
        case membership
        /// Source rows only (the detail panel's "source"); shown values unchanged.
        case sources
    }

    public var seq: Int64
    public var tracksInserted: Set<String> = []
    public var tracksUpdated: [String: Set<FieldGroup>] = [:]
    public var tracksDeleted: Set<String> = []
    /// Play counts, likes, scores: kept apart so playback does not refresh lists.
    public var stats: Set<String> = []
    public var albums: Set<String> = []
    public var artists: Set<String> = []
    /// Playlist rows (name, description, artwork mode, created or deleted).
    public var playlists: Set<String> = []
    /// Playlists whose members or member order changed.
    public var playlistEntries: Set<String> = []
    public var sources: Set<String> = []
    /// Owners whose artwork, lyrics or motion artwork changed.
    public var resources: Set<String> = []
    /// Tracks whose playability changed.
    public var media: Set<String> = []
    /// `scope_type:scope_id` of changed sort choices and custom orders.
    public var orders: Set<String> = []
    public var settings: Set<String> = []
    /// Playback history rows added or removed.
    public var history = false

    public init(seq: Int64) { self.seq = seq }

    public var isEmpty: Bool {
        tracksInserted.isEmpty && tracksUpdated.isEmpty && tracksDeleted.isEmpty && stats.isEmpty && albums.isEmpty
            && artists.isEmpty && playlists.isEmpty && playlistEntries.isEmpty && sources.isEmpty && resources.isEmpty
            && media.isEmpty && orders.isEmpty && settings.isEmpty && !history
    }
}

public enum ChangeEvent: Sendable, Equatable {
    case batch(LibraryChangeBatch)
    /// The subscriber fell behind; everything up to `seq` is folded into
    /// "the whole scope is invalid" (rule 5).
    case overflow(seq: Int64)

    public var seq: Int64 {
        switch self {
        case .batch(let batch): batch.seq
        case .overflow(let seq): seq
        }
    }
}

/// One subscriber's bounded queue. Memory does not grow with write speed:
/// at `capacity` the backlog collapses into a single overflow event.
public final class ChangeSubscription: @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [ChangeEvent] = []
    private var waiter: CheckedContinuation<ChangeEvent?, Never>?
    private var finished = false
    let capacity: Int
    public private(set) var maxQueued = 0
    public private(set) var overflows = 0

    init(capacity: Int) { self.capacity = capacity }

    func deliver(_ batch: LibraryChangeBatch) {
        lock.lock()
        if finished { lock.unlock(); return }
        if let waiter {
            self.waiter = nil
            lock.unlock()
            waiter.resume(returning: .batch(batch))
            return
        }
        if case .overflow? = queue.last, queue.count == 1 {
            queue[0] = .overflow(seq: batch.seq)
        } else if queue.count >= capacity {
            queue = [.overflow(seq: batch.seq)]
            overflows += 1
        } else {
            queue.append(.batch(batch))
        }
        maxQueued = max(maxQueued, queue.count)
        lock.unlock()
    }

    public func next() async -> ChangeEvent? {
        await withCheckedContinuation { continuation in
            lock.lock()
            if !queue.isEmpty {
                let event = queue.removeFirst()
                lock.unlock()
                continuation.resume(returning: event)
            } else if finished {
                lock.unlock()
                continuation.resume(returning: nil)
            } else {
                waiter = continuation
                lock.unlock()
            }
        }
    }

    public func cancel() {
        lock.lock()
        finished = true
        queue = []
        let waiter = self.waiter
        self.waiter = nil
        lock.unlock()
        waiter?.resume(returning: nil)
    }
}

/// Delivers batches strictly in `seq` order, even when two writers'
/// post-commit publishes race; holds early ones until the gap fills.
public final class ChangeHub: @unchecked Sendable {
    private let lock = NSLock()
    private var subscribers: [ObjectIdentifier: ChangeSubscription] = [:]
    private var nextSeq: Int64
    private var early: [Int64: LibraryChangeBatch] = [:]

    public init(after seq: Int64) { nextSeq = seq + 1 }

    public func subscribe(capacity: Int = 64) -> ChangeSubscription {
        let subscription = ChangeSubscription(capacity: capacity)
        lock.lock(); subscribers[ObjectIdentifier(subscription)] = subscription; lock.unlock()
        return subscription
    }

    public func unsubscribe(_ subscription: ChangeSubscription) {
        lock.lock(); subscribers[ObjectIdentifier(subscription)] = nil; lock.unlock()
        subscription.cancel()
    }

    public func publish(_ batch: LibraryChangeBatch) {
        lock.lock()
        early[batch.seq] = batch
        var ready: [LibraryChangeBatch] = []
        while let next = early.removeValue(forKey: nextSeq) {
            ready.append(next)
            nextSeq += 1
        }
        let targets = Array(subscribers.values)
        // Delivery stays under the lock so two publishers cannot interleave.
        for batch in ready { for subscriber in targets { subscriber.deliver(batch) } }
        lock.unlock()
    }
}

extension LibraryStore {
    /// A write command: advances `change_seq` in the same transaction and
    /// returns the batch; the caller publishes it after the commit.
    package func command(_ body: @Sendable (Database, inout LibraryChangeBatch) throws -> Void) throws -> LibraryChangeBatch {
        let batch = try pool.write { db in
            let seq = try Int64.fetchOne(db, sql: "UPDATE library SET change_seq = change_seq + 1 RETURNING change_seq") ?? 0
            var batch = LibraryChangeBatch(seq: seq)
            try body(db, &batch)
            return batch
        }
        // Every advanced change_seq is published, or the hub would wait on the gap.
        changes.publish(batch)
        return batch
    }
}

/// What a page model depends on (§8.2 table). The App's query models
/// declare one and requery only for batches it says matter.
public struct ChangeDependency: Sendable {
    /// Lists other than track lists.
    public enum Collection: Sendable, Hashable { case albums, artists, playlists, sources, settings, history }

    public var membership: TrackScope?
    public var orderedBy: TrackSort?
    public var rows: Bool
    public var stats: Bool
    /// Specific tracks (the current track, a detail panel).
    public var tracks: Set<String>
    public var collections: Set<Collection>
    /// Sort choices and custom orders the result follows.
    public var orders: Set<OrderScope>

    public init(membership: TrackScope? = nil, orderedBy: TrackSort? = nil, rows: Bool = false, stats: Bool = false,
                tracks: Set<String> = [], collections: Set<Collection> = [], orders: Set<OrderScope> = []) {
        self.membership = membership
        self.orderedBy = orderedBy
        self.rows = rows
        self.stats = stats
        self.tracks = tracks
        self.collections = collections
        self.orders = orders
    }

    /// Whether the ID list must be fetched again.
    public func listAffected(by batch: LibraryChangeBatch) -> Bool {
        guard let membership else { return stats && !batch.stats.isEmpty }
        if !batch.tracksInserted.isEmpty || !batch.tracksDeleted.isEmpty { return true }
        let moved = batch.tracksUpdated.values.contains { !$0.isDisjoint(with: [.order, .membership]) }
        if moved { return true }
        if let orderedBy, [.playCount, .preference].contains(orderedBy), !batch.stats.isEmpty { return true }
        switch membership {
        case .playlist(let id), .album(let id), .artist(let id):
            if membership.isPlaylist, batch.playlistEntries.contains(id) || batch.playlists.contains(id) { return true }
            if orderedBy == .custom, batch.orders.contains("\(membership.orderScopeType):\(id)") { return true }
        case .folder(let source, _):
            if batch.sources.contains(source) || !batch.media.isEmpty { return true }
        case .all:
            break
        }
        return false
    }

    /// Visible rows whose content changed (no list refetch).
    public func rowsAffected(by batch: LibraryChangeBatch, visible: Set<String>) -> Set<String> {
        changedRows(in: batch).intersection(visible)
    }

    /// Track rows whose shown content changed; a row cache drops the ones it holds.
    public func changedRows(in batch: LibraryChangeBatch) -> Set<String> {
        guard rows else { return [] }
        var changed = Set(batch.tracksUpdated.filter { $0.value.contains(.display) }.keys)
        changed.formUnion(batch.resources)
        changed.formUnion(batch.media)
        if stats { changed.formUnion(batch.stats) }
        return changed
    }

    /// What a batch means for a page with this dependency: requery, drop
    /// some cached rows, both, or nothing.
    public func invalidation(by batch: LibraryChangeBatch) -> Invalidation {
        let rows = changedRows(in: batch)
        if listAffected(by: batch) || collectionsAffected(by: batch) || !tracksAffected(by: batch).isEmpty {
            return rows.isEmpty ? .all : .allAndRows(rows)
        }
        return rows.isEmpty ? .none : .rows(rows)
    }

    /// The declared tracks that changed in any way, deletion included.
    public func tracksAffected(by batch: LibraryChangeBatch) -> Set<String> {
        guard !tracks.isEmpty else { return [] }
        var changed = Set(batch.tracksUpdated.keys).union(batch.tracksDeleted).union(batch.resources).union(batch.media)
        if stats { changed.formUnion(batch.stats) }
        return changed.intersection(tracks)
    }

    /// A declared collection list must be fetched again.
    public func collectionsAffected(by batch: LibraryChangeBatch) -> Bool {
        if orders.contains(where: { batch.orders.contains($0.key) }) { return true }
        let tracksChanged = !batch.tracksInserted.isEmpty || !batch.tracksDeleted.isEmpty
            || batch.tracksUpdated.values.contains { $0.contains(.membership) }
        for collection in collections {
            switch collection {
            case .albums: if tracksChanged || !batch.albums.isEmpty { return true }
            case .artists: if tracksChanged || !batch.artists.isEmpty { return true }
            case .playlists: if !batch.playlists.isEmpty || !batch.playlistEntries.isEmpty || !batch.tracksDeleted.isEmpty { return true }
            case .sources: if !batch.sources.isEmpty { return true }
            case .settings: if !batch.settings.isEmpty || !batch.orders.isEmpty { return true }
            case .history: if batch.history { return true }
            }
        }
        return false
    }

    /// Anything this dependency cares about.
    public func affected(by batch: LibraryChangeBatch, visible: Set<String> = []) -> Bool {
        listAffected(by: batch) || !rowsAffected(by: batch, visible: visible).isEmpty
            || !tracksAffected(by: batch).isEmpty || collectionsAffected(by: batch)
    }
}
