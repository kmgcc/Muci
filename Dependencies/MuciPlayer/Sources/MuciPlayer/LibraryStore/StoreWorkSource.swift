//
//  StoreWorkSource.swift
//  kmgccc_player
//
//  A backlog of a library for the app's background scheduler (design
//  §18). What is outstanding is a database query, so the scheduler, which
//  asks on the main thread, looks at the last answer: it is read again when
//  it runs out, when the library changes, and when a failed item is due.
//  Items the listener asks for, or playback needs soon, go before it.
//

import Foundation
import MuciBackgroundWork
import MuciFoundation
import MuciLibraryStore
import Observation

@MainActor
@Observable
public final class StoreWorkSource: BackgroundWorkSource {
    struct Definition {
        var name: String
        var domain: BackgroundWorkDomain
        var resources: BackgroundWorkResources
        /// Items are named by what the query returns: an ID or a hash.
        var load: @MainActor () async throws -> Backlog<String>
        /// When the first failed item after the given time may be tried
        /// again (ms since 1970).
        var nextRetry: (@MainActor (Int64) async throws -> Int64?)?
        var isEnabled: @MainActor () -> Bool = { true }
        /// The backlog has waited too long for spare capacity: it is done soon.
        var isOverdue: (@MainActor () async throws -> Bool)?
        /// Which changes may add or settle items.
        var follows: @MainActor (LibraryChangeBatch) -> Bool = { _ in true }
        /// Items one unit takes.
        var unitSize = 1
        var work: @MainActor ([String], BackgroundWorkPriority, BackgroundWorkContext) async -> BackgroundWorkOutcome
    }

    private struct Unit {
        var items: [String]
        var priority: BackgroundWorkPriority
        var context: BackgroundWorkContext?
    }

    @ObservationIgnored public nonisolated let sourceID: String
    @ObservationIgnored public nonisolated let domain: BackgroundWorkDomain
    @ObservationIgnored public nonisolated let resources: BackgroundWorkResources
    @ObservationIgnored public let owner: BackgroundWorkOwner
    public private(set) var progress = BackgroundWorkProgress.empty
    private(set) var isLoaded = false
    /// The listener paused this backlog.
    private(set) var isPaused = false

    @ObservationIgnored private let definition: Definition
    @ObservationIgnored private weak var scheduler: BackgroundWorkScheduler?
    @ObservationIgnored private var items: [String] = []
    /// Asked for one by one, in order.
    @ObservationIgnored private var requests: [BackgroundWorkPriority: [String]] = [:]
    @ObservationIgnored private var requested: [String: BackgroundWorkPriority] = [:]
    /// By unit ID, which is the first item.
    @ObservationIgnored private var units: [String: Unit] = [:]
    @ObservationIgnored private var refresh: Task<Void, Never>?
    @ObservationIgnored private var isStale = false
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var isClosed = false

    init(_ definition: Definition, libraryID: UUID, owner: BackgroundWorkOwner, scheduler: BackgroundWorkScheduler) {
        self.definition = definition
        sourceID = "\(definition.name):\(libraryID.uuidString)"
        domain = definition.domain
        resources = definition.resources
        self.owner = owner
        self.scheduler = scheduler
    }

    func start() {
        guard !isClosed else { return }
        scheduler?.register(self)
        reload()
    }

    func close() {
        isClosed = true
        refresh?.cancel()
        retry?.cancel()
        for unit in units.values { unit.context?.cancel() }
        items = []
        requests = [:]
        requested = [:]
        scheduler?.unregister(sourceID: sourceID)
    }

    // MARK: What is outstanding

    /// Reads the backlog again. Calls made while one is waiting join it, so
    /// a library that changes all the time is not read all the time.
    func reload(after delay: Duration = .zero) {
        guard !isClosed else { return }
        guard refresh == nil else { isStale = true; return }
        refresh = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            while let self, !self.isClosed, !Task.isCancelled {
                self.isStale = false
                await self.read()
                guard self.isStale else { break }
                try? await Task.sleep(for: .seconds(1))
            }
            self?.refresh = nil
        }
    }

    private func read() async {
        do {
            let time = LibraryStore.nowMs()
            let backlog = try await definition.load()
            guard !isClosed else { return }
            let taken = Set(units.values.flatMap(\.items))
            items = backlog.items.filter { !taken.contains($0) }
            progress = BackgroundWorkProgress(completed: backlog.completed, failed: backlog.failed, remaining: backlog.remaining)
            isLoaded = true
            try await planRetry(after: time)
            if !items.isEmpty { scheduler?.noteWorkAvailable() }
            if !items.isEmpty, try await definition.isOverdue?() == true { request(items, priority: .upcoming) }
        } catch StoreLibrarySessionError.closed {
        } catch {
            Log.error("[StoreWork] \(definition.name): backlog not read: \(error)", category: .library)
        }
    }

    /// `time`: when the backlog was read. What was due by then is in it, or
    /// cannot be worked on; reading again would not change that.
    private func planRetry(after time: Int64) async throws {
        let next = try await definition.nextRetry?(time)
        retry?.cancel()
        guard let next else { return }
        let delay = max(1, Double(next - LibraryStore.nowMs()) / 1000)
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.reload()
        }
    }

    func apply(_ event: ChangeEvent) {
        switch event {
        case .batch(let batch): if definition.follows(batch) { reload(after: .seconds(2)) }
        case .overflow: reload(after: .seconds(2))
        }
    }

    // MARK: Control

    func setPaused(_ isPaused: Bool) {
        guard self.isPaused != isPaused else { return }
        self.isPaused = isPaused
        for unit in units.values where unit.priority == .idleBatch { unit.context?.setPaused(isPaused) }
        if !isPaused { scheduler?.noteWorkAvailable() }
    }

    /// Stops backlog work at its next checkpoint; it stays outstanding.
    func cancelIdleWork() { cancel { $0.priority == .idleBatch } }

    /// Puts items before the backlog. One asked for already only moves up.
    public func request(_ ids: [String], priority: BackgroundWorkPriority) {
        guard !isClosed, priority != .idleBatch else { return }
        for id in ids {
            if let current = requested[id] {
                guard priority < current else { continue }
                requests[current]?.removeAll { $0 == id }
            }
            if priority == .upcoming {
                scheduler?.noteSampledSourceEnqueue(sourceID: sourceID, domain: domain, unitID: id)
            } else {
                scheduler?.withdrawSampledSourceQueue(sourceID: sourceID, unitID: id)
            }
            requested[id] = priority
            requests[priority, default: []].append(id)
        }
        scheduler?.noteWorkAvailable()
    }

    /// Drops what was asked for, also when it is being worked on.
    func withdraw(_ ids: [String]) {
        let ids = Set(ids)
        forget(ids)
        cancel { !$0.items.allSatisfy { !ids.contains($0) } }
    }

    func isRequested(_ id: String) -> BackgroundWorkPriority? { requested[id] }

    private func forget(_ ids: Set<String>) {
        let known = ids.filter { requested.removeValue(forKey: $0) != nil }
        guard !known.isEmpty else { return }
        for priority in requests.keys { requests[priority]?.removeAll { known.contains($0) } }
    }

    private func cancel(_ matches: (Unit) -> Bool) {
        let ids = units.filter { matches($0.value) }.map(\.key)
        if !ids.isEmpty { scheduler?.cancelRunningUnits(sourceID: sourceID, unitIDs: Set(ids)) }
    }

    // MARK: BackgroundWorkSource

    public var telemetryBacklog: Int? { progress.remaining }

    /// Backlog work is there and may run.
    var hasIdleWork: Bool {
        units.values.contains { $0.priority == .idleBatch } || (!isClosed && !isPaused && definition.isEnabled() && !items.isEmpty)
    }

    private func next(_ priority: BackgroundWorkPriority, excluding: Set<String>) -> String? {
        guard !isClosed else { return nil }
        guard priority == .idleBatch else {
            return requests[priority]?.first { !excluding.contains($0) && units[$0] == nil }
        }
        guard !isPaused, definition.isEnabled(), !units.values.contains(where: { $0.priority == .idleBatch }) else { return nil }
        return items.first { !excluding.contains($0) && requested[$0] == nil && units[$0] == nil }
    }

    public func hasWork(priority: BackgroundWorkPriority, excluding: Set<String>) -> Bool { next(priority, excluding: excluding) != nil }

    public func nextUnit(priority: BackgroundWorkPriority, excluding: Set<String>) -> BackgroundWorkUnit? {
        guard let first = next(priority, excluding: excluding) else { return nil }
        var batch = [first]
        if priority == .idleBatch, definition.unitSize > 1 {
            batch += items.filter { $0 != first && !excluding.contains($0) && requested[$0] == nil && units[$0] == nil }.prefix(definition.unitSize - 1)
        }
        units[first] = Unit(items: batch, priority: priority)
        return BackgroundWorkUnit(id: first, priority: priority) { [weak self, batch] context in
            await self?.run(first, batch, priority, context) ?? .cancelled
        }
    }

    private func run(_ id: String, _ batch: [String], _ priority: BackgroundWorkPriority, _ context: BackgroundWorkContext) async -> BackgroundWorkOutcome {
        guard !isClosed, priority != .idleBatch || definition.isEnabled() else { return .cancelled }
        units[id]?.context = context
        return await definition.work(batch, priority, context)
    }

    public func unitDidEnd(unitID: String, outcome: BackgroundWorkOutcome) {
        guard let unit = units.removeValue(forKey: unitID), !isClosed, outcome != .cancelled else { return }
        let done = Set(unit.items)
        forget(done)
        let listed = items.count
        items.removeAll { done.contains($0) }
        // Work outside the list: whether it was in the backlog is the
        // database's to say.
        guard unit.priority == .idleBatch else {
            if items.count != listed { reload(after: .seconds(1)) }
            return
        }
        progress.remaining = max(0, progress.remaining - done.count)
        if case .failed = outcome { progress.failed += done.count } else { progress.completed += done.count }
        // Failed work sets the time of its next try.
        if items.isEmpty || outcome != .completed { reload() }
    }
}
