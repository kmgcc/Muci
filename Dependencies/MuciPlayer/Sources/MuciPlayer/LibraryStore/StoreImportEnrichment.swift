//
//  StoreImportEnrichment.swift
//  kmgccc_player
//
//  Completes songs that came in, from files or from a server: lyrics,
//  cover and details, then what their
//  artists and albums lack (design §18). The commit that adds a song queues
//  its job, so closing the app only postpones the work. The sidebar and the
//  status window follow the songs of this session; a retry hours later
//  runs without them.
//

import Foundation
import MuciBackgroundWork
import MuciFoundation
import MuciLibraryStore
import Observation

@MainActor
@Observable
public final class StoreImportEnrichment {
    public struct Progress: Equatable {
        public var total = 0
        public var completed = 0
        public var failed = 0

        public var sidebarText: String { "已补全 \(completed)/\(total)" }
    }

    private struct Row {
        var id: String
        var title: String
        var artist: String
        var status = ImportEnrichmentRowStatus.waiting
        var active: [String] = []
        var failed: [String] = []

        var isSettled: Bool { status == .completed || status == .failed }
    }

    public private(set) var progress = Progress()
    public private(set) var completionSummary: ImportEnrichmentCompletionSummary?
    private var items: [String: Row] = [:]
    private var order: [String] = []
    /// Albums put in the catalog's order, or why they could not be.
    @ObservationIgnored var onAlbumOrdering: ((AlbumOrderingOutcome) -> Void)?
    /// Artists and albums of these songs still waiting.
    private var entities: Set<String> = []
    /// Songs that left the library in this session.
    @ObservationIgnored private var removed: Set<String> = []
    /// The result of this round was shown.
    @ObservationIgnored private var isReported = false

    @ObservationIgnored private let session: StoreLibrarySession
    @ObservationIgnored private let lookups: StoreEnrichmentLookups
    @ObservationIgnored private let lender: BackgroundWorkLender
    /// Off in tests: the jobs stay queued.
    @ObservationIgnored private let isOnline: Bool
    @ObservationIgnored private var workers: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var isAsked = false
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var waiters: [UUID: (ids: Set<String>, resume: CheckedContinuation<Void, Never>)] = [:]
    /// Changes to the library that must not queue behind an import waiting
    /// for its lookups.
    @ObservationIgnored private var waitHolds = 0
    @ObservationIgnored private var isClosed = false

    private static let workerCount = 2
    private static let attemptsPerPart = 2
    private static let leaseWait: Duration = .seconds(30)

    init(session: StoreLibrarySession, services: LibraryCacheServices, lender: BackgroundWorkLender, isOnline: Bool) {
        self.session = session
        self.lender = lender
        self.isOnline = isOnline
        lookups = StoreEnrichmentLookups(session: session, services: services)
    }

    // MARK: Status

    public var hasOutstandingWork: Bool { !entities.isEmpty || items.values.contains { !$0.isSettled } }

    public var rows: [ImportEnrichmentRowSnapshot] {
        order.compactMap { items[$0] }.compactMap { row in
            UUID(uuidString: row.id).map {
                ImportEnrichmentRowSnapshot(id: $0, title: row.title, artist: row.artist, status: row.status,
                                            activePartLabels: row.active, failedPartLabels: row.failed)
            }
        }
    }

    public func isWorking(on id: UUID) -> Bool { items[id.uuidString].map { !$0.isSettled } ?? false }

    public func dismissCompletionSummary() { completionSummary = nil }

    // MARK: Songs

    /// Takes up what an earlier session left queued.
    func start() async {
        guard isOnline else { return }
        let waiting = try? await session.read { try $0.jobs([.enrichTrack], states: [.queued], minimumPriority: JobRequest.importPriority, limit: 5_000) }
        let due = (waiting ?? []).filter { $0.attempts == 0 }.compactMap { $0.target?.id }
        if !due.isEmpty { await follow(due) }
        wake()
        await planRetry()
    }

    /// Songs an import just added; their jobs are in the database already.
    func imported(_ ids: [String]) async {
        guard isOnline, !isClosed, !ids.isEmpty else { return }
        await follow(ids)
        await queueEntities(of: ids)
        wake()
    }

    /// A server's songs that it has no lyrics or cover for, each looked up
    /// once and not again with every reading of its list.
    func serverSongs(_ ids: [String]) async {
        guard isOnline, !isClosed, !ids.isEmpty else { return }
        do {
            try await session.read { _ = try $0.enqueueJobs(ids.map { JobRequest(kind: .enrichTrack, target: .track($0), priority: JobRequest.importPriority) }, unlessRecorded: true) }
        } catch { return Log.error("[ImportEnrichment] server songs not queued: \(error)", category: .import) }
        await imported(ids)
    }

    /// The song being heard goes before the others.
    func lookUpPlaying(_ id: String) async {
        guard isOnline, !isClosed else { return }
        let added: Void? = try? await session.read {
            _ = try $0.enqueueJobs([JobRequest(kind: .enrichTrack, target: .track(id), priority: JobRequest.userPriority)])
        }
        if added != nil { wake() }
    }

    /// Looks these songs up at the listener's request.
    func request(_ ids: [String]) async throws {
        try await session.read { _ = try $0.enqueueJobs(ids.map { JobRequest(kind: .enrichTrack, target: .track($0), priority: JobRequest.userPriority) }) }
        await imported(ids)
    }

    /// An artist page without a cover was opened: looked up once, with the
    /// artist's details.
    public func lookUpArtist(_ id: String) async {
        guard !isClosed else { return }
        let added = try? await session.read {
            try $0.enqueueJobs([JobRequest(kind: .enrichArtist, target: .artist(id), priority: JobRequest.userPriority)], unlessRecorded: true)
        }
        if let added, added > 0 { wake() }
    }

    /// Waits until these songs are done, and names what was not found.
    func wait(for ids: [String]) async -> [String] {
        let waited = Set(ids.filter { items[$0] != nil })
        let key = UUID()
        if waitHolds == 0, waited.contains(where: { items[$0]?.isSettled == false }) {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    guard !Task.isCancelled, !isClosed, waitHolds == 0 else { return continuation.resume() }
                    waiters[key] = (waited, continuation)
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.waiters.removeValue(forKey: key)?.resume.resume() }
            }
        }
        return ids.compactMap { id in
            guard let row = items[id], !row.failed.isEmpty else { return nil }
            return "\(row.title)：\(row.failed.joined(separator: "、"))暂未补全"
        }
    }

    /// Until `resumeWaits`, nobody waits for lookups; they go on by themselves.
    func suspendWaits() {
        waitHolds += 1
        for waiter in waiters.values { waiter.resume.resume() }
        waiters.removeAll()
    }

    func resumeWaits() { waitHolds -= 1 }

    /// Songs that left the library have nothing left to look up. Their
    /// queued jobs went with them, so no worker would settle their rows.
    func apply(_ event: ChangeEvent) {
        switch event {
        case .batch(let batch):
            if !batch.tracksDeleted.isEmpty { forget(batch.tracksDeleted) }
        case .overflow:
            guard !items.isEmpty else { return }
            Task { await forgetMissing() }
        }
    }

    private func forgetMissing() async {
        let known = Array(items.keys)
        var missing = Set(known)
        for start in stride(from: 0, to: known.count, by: 500) {
            let chunk = Array(known[start..<min(start + 500, known.count)])
            guard let found = try? await session.read({ try $0.enrichmentTracks(chunk).map(\.id) }) else { return }
            missing.subtract(found)
        }
        if !missing.isEmpty { forget(missing) }
    }

    func close() async {
        isClosed = true
        retry?.cancel()
        let running = Array(workers.values)
        running.forEach { $0.cancel() }
        for task in running { await task.value }
        for waiter in waiters.values { waiter.resume.resume() }
        waiters.removeAll()
    }

    private func follow(_ ids: [String]) async {
        // A finished round leaves the list when the next one starts.
        if !hasOutstandingWork {
            items.removeAll()
            order.removeAll()
            completionSummary = nil
            isReported = false
        }
        for start in stride(from: 0, to: ids.count, by: 500) {
            let chunk = Array(ids[start..<min(start + 500, ids.count)])
            guard let names = try? await session.read({ try $0.enrichmentTracks(chunk).map { ($0.id, $0.title, $0.artist) } }) else { return }
            for (id, title, artist) in names where items[id]?.isSettled != false && !removed.contains(id) {
                if items[id] == nil { order.append(id) }
                items[id] = Row(id: id, title: title, artist: artist)
            }
        }
        publish()
    }

    private func queueEntities(of ids: [String], inRound: Bool = true) async {
        do {
            let targets = try await session.read { store -> [JobTarget] in
                var targets: Set<JobTarget> = []
                for start in stride(from: 0, to: ids.count, by: 500) {
                    targets.formUnion(try store.enrichmentEntities(ofTracks: Array(ids[start..<min(start + 500, ids.count)])))
                }
                try store.enqueueJobs(targets.map {
                    JobRequest(kind: $0.type == "album" ? .enrichAlbum : .enrichArtist, target: $0, priority: JobRequest.importPriority)
                })
                return Array(targets)
            }
            if inRound { entities.formUnion(targets.map(\.id)) }
        } catch {
            Log.error("[ImportEnrichment] artists and albums not queued: \(error)", category: .import)
        }
    }

    // MARK: Workers

    private func wake() {
        guard isOnline, !isClosed else { return }
        isAsked = true
        while workers.count < Self.workerCount {
            let id = UUID()
            workers[id] = Task(priority: .utility) { [weak self] in
                await self?.work()
                self?.ended(id)
            }
        }
    }

    private func ended(_ id: UUID) {
        workers[id] = nil
        guard !isClosed else { return }
        if isAsked { return wake() }
        if workers.isEmpty { finishRound() }
    }

    private func work() async {
        while !isClosed, !Task.isCancelled {
            isAsked = false
            let generation = session.jobGeneration
            let claimed = try? await session.read {
                try $0.claimJob(JobKind.enrichment, generation: generation, minimumPriority: JobRequest.importPriority)
            }
            guard let job = claimed ?? nil, let target = job.target else { return }
            do {
                let failure = job.kind == .enrichTrack ? try await complete(track: target.id) : try await complete(entity: target)
                let isGone = removed.contains(target.id)
                try await session.read { store in
                    if let failure, !isGone { try store.failJob(job.id, generation: generation, error: failure) } else { try store.finishJob(job.id, generation: generation) }
                }
                if failure != nil, !isGone { await planRetry() }
            } catch {
                let isStopped = isClosed || Task.isCancelled || error is CancellationError
                let isGone = removed.contains(target.id)
                if !isStopped, !isGone { Log.error("[ImportEnrichment] \(job.kind.rawValue) not completed: \(error)", category: .import) }
                let message = String(describing: error)
                // Outside the cancelled task, whose reads may not run.
                let session = self.session
                try? await Task {
                    try await session.read { store in
                        if isStopped {
                            try store.releaseJob(job.id, generation: generation)
                        } else if isGone {
                            try store.finishJob(job.id, generation: generation)
                        } else {
                            try store.failJob(job.id, generation: generation, error: message)
                        }
                    }
                }.value
                if isStopped { return }
                settle(target.id, failed: job.kind == .enrichTrack ? ["歌曲信息"] : [])
            }
        }
    }

    /// The message of the last lookup that could not be made; nothing found
    /// is an answer.
    private func complete(track id: String) async throws -> String? {
        guard let track = try await session.read({ try $0.enrichmentTrack(id) }) else {
            forget([id])
            return nil
        }
        // One disc image's songs share their album's cover, looked up once
        // with the album.
        let isProgram = track.programScope != nil
        var failure: String?
        var missing: [String] = []
        func part(_ label: String, counts: Bool, _ look: () async throws -> StoreEnrichmentLookups.Outcome) async throws -> StoreEnrichmentLookups.Outcome {
            guard !removed.contains(id) else { return .unneeded }
            items[id]?.status = .running
            items[id]?.active = [label]
            let outcome = try await self.attempt(look)
            switch outcome {
            case .failed(let message):
                failure = message
                if counts { missing.append(label) }
            case .nothingFound: if counts { missing.append(label) }
            case .written, .unneeded: break
            }
            return outcome
        }
        _ = try await part("歌词", counts: true) { try await lookups.lyrics(track) }
        if !isProgram { _ = try await part("封面", counts: true) { try await lookups.cover(track) } }
        // Last: it may name the album, after which the song is asked about
        // with that name.
        let details = try await part("歌曲信息", counts: isProgram) { try await lookups.metadata(track) }
        if case .written = details, track.missing.contains(.album) { await queueEntities(of: [id], inRound: items[id] != nil) }
        settle(id, failed: missing)
        return failure
    }

    private func complete(entity target: JobTarget) async throws -> String? {
        defer { entities.remove(target.id) }
        // Its songs may have left the library meanwhile.
        guard let entity = try await session.read({ try $0.enrichmentEntity(target) }), !entity.trackIDs.isEmpty else { return nil }
        var failure: String?
        for look in [lookups.information, lookups.artwork] {
            if case .failed(let message) = try await attempt({ try await look(entity) }) { failure = message }
        }
        // After the details, which can name the catalog's album.
        if target.type == "album" {
            try Task.checkCancellation()
            let outcome = await StoreAlbumOrdering(session: session).organizeImported(target.id)
            if !Task.isCancelled { onAlbumOrdering?(outcome) }
        }
        return failure
    }

    /// A failed request is made once more at once; later tries are the queue's.
    private func attempt(_ look: () async throws -> StoreEnrichmentLookups.Outcome) async throws -> StoreEnrichmentLookups.Outcome {
        var outcome = StoreEnrichmentLookups.Outcome.unneeded
        for _ in 0..<Self.attemptsPerPart {
            try Task.checkCancellation()
            let lease = await lender.acquireLease(domain: .importEnrichment, priority: .userRequested, resources: [.network], waitTimeout: Self.leaseWait).lease
            defer { lease?.release() }
            try Task.checkCancellation()
            outcome = try await look()
            guard case .failed = outcome else { return outcome }
        }
        return outcome
    }

    // MARK: Rows

    private func settle(_ id: String, failed: [String]) {
        guard items[id] != nil else { return }
        items[id]?.status = failed.isEmpty ? .completed : .failed
        items[id]?.active = []
        items[id]?.failed = failed
        publish()
    }

    private func forget(_ ids: Set<String>) {
        removed.formUnion(ids)
        let shown = ids.filter { items[$0] != nil }
        guard !shown.isEmpty else { return }
        for id in shown { items[id] = nil }
        order.removeAll { shown.contains($0) }
        if completionSummary != nil { completionSummary = items.isEmpty ? nil : summary }
        publish()
        if workers.isEmpty { finishRound() }
    }

    private func publish() {
        var next = Progress()
        next.total = items.count
        for row in items.values where row.isSettled {
            next.completed += 1
            if row.status == .failed { next.failed += 1 }
        }
        if progress != next { progress = next }
        for (key, waiter) in waiters where !waiter.ids.contains(where: { items[$0]?.isSettled == false }) {
            waiters[key] = nil
            waiter.resume.resume()
        }
    }

    private func finishRound() {
        entities.removeAll()
        guard !items.isEmpty, !isReported, !items.values.contains(where: { !$0.isSettled }) else { return }
        isReported = true
        let summary = summary
        completionSummary = summary
        Log.info("[ImportEnrichment] done songs=\(summary.totalCount) incomplete=\(summary.failedCount)", category: .import)
    }

    private var summary: ImportEnrichmentCompletionSummary {
        let failed = order.filter { items[$0]?.status == .failed }
        return ImportEnrichmentCompletionSummary(totalCount: items.count, failedCount: failed.count,
                                                 failedTrackIDs: failed.compactMap(UUID.init(uuidString:)))
    }

    private func planRetry() async {
        guard !isClosed, let next = (try? await session.read { try $0.nextJobRetry(JobKind.enrichment, after: LibraryStore.nowMs()) }) ?? nil else { return }
        retry?.cancel()
        let delay = max(1, Double(next - LibraryStore.nowMs()) / 1000)
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.wake()
        }
    }
}
