//
//  StoreSyncService.swift
//  kmgccc_player
//
//  Keeps a library in step with its files (design §12). Disks tell what
//  changed through FSEvents; only those folders are looked at again. With
//  nothing changing there is no timer and no disk access.
//

import AppKit
import Foundation
import MuciBackgroundWork
import MuciFoundation
import MuciLibraryStore
import Observation

@MainActor
@Observable
public final class StoreSyncService {
    /// What is looked at on its own, one look at a time.
    private enum Unit: Hashable {
        case source(String)
        /// Files chosen one by one, and audio made from other files.
        case looseFiles
        /// A managed library's own copies.
        case managedMedia
    }

    /// What one look came to.
    public struct Outcome: Sendable {
        var newTracks = 0
        var missing = 0
        /// Songs a new CUE sheet divides; the sidebar offers it.
        var splits = 0
        /// Files whose songs were removed from the library.
        var skipped = 0
        var failed = false
    }

    private struct Watch {
        var stream: VolumeEventStream
        var folders: [String]
        var lastEventID: UInt64?
    }

    /// Sources the listener asked to scan.
    public private(set) var scanning: Set<String> = []
    public private(set) var isScanningAll = false
    /// Sources whose last look failed.
    public private(set) var failed: Set<String> = []
    public private(set) var isAutomatic = true

    public nonisolated static let automaticKey = "automaticScanEnabled"
    private static let debounce: TimeInterval = 1.5
    private static let longestWait: TimeInterval = 10
    private static let maxRunning = 2
    /// Between two looks at folders whose events do not arrive.
    private static let unwatchedInterval: TimeInterval = 30
    /// Older event histories may have lost their start.
    private static let cursorLifetimeMs: Int64 = 7 * 24 * 3600 * 1000

    @ObservationIgnored private weak var session: StoreLibrarySession?
    @ObservationIgnored private weak var uiState: UIStateViewModel?
    @ObservationIgnored private let lender: BackgroundWorkLender
    @ObservationIgnored private var sources: [SyncSource] = []
    @ObservationIgnored private var sourcesRound = 0
    @ObservationIgnored private var appliedSourcesRound = 0
    @ObservationIgnored private var roots: [String: URL] = [:]
    @ObservationIgnored private var watches: [DeviceVolume: Watch] = [:]
    /// Whether a disk gives no events, and when its folders were last looked at.
    @ObservationIgnored private var hasUnwatched = false
    @ObservationIgnored private var watchingRound = 0
    @ObservationIgnored private var unwatchedLookedAt: TimeInterval = 0
    /// Paths as events spell them.
    @ObservationIgnored private var watchedRoots: [DeviceVolume: [(unit: Unit, path: String)]] = [:]
    @ObservationIgnored private var looseFolders: [String: String] = [:]
    @ObservationIgnored private var knownLooseFolders: Set<String> = []
    /// Sources that came in while the library was open. Their import reads
    /// them, so only later changes are looked at; a cancelled import does not
    /// go on by itself. They are looked at whole when the library opens next.
    @ObservationIgnored private var added: Set<String> = []
    /// Sources taken out of the library: nothing looks at them any more.
    @ObservationIgnored private var leaving: Set<String> = []
    /// Where unreachable source folders were last.
    @ObservationIgnored private var lostFolders: Set<String> = []
    @ObservationIgnored private var pending: [Unit: DirtyFolders] = [:]
    @ObservationIgnored private var firstNoted: [Unit: TimeInterval] = [:]
    @ObservationIgnored private var delays: [Unit: Task<Void, Never>] = [:]
    @ObservationIgnored private var queue: [Unit] = []
    @ObservationIgnored private var running: [Unit: Task<Void, Never>] = [:]
    @ObservationIgnored private var runningRequested: Set<Unit> = []
    @ObservationIgnored private var waiters: [Unit: [CheckedContinuation<Outcome, Never>]] = [:]
    /// Files that could not come in, as they were then: tried again only
    /// when they change.
    @ObservationIgnored private var refusedFiles: [String: ImportFileStat] = [:]
    /// Files whose split was offered: only a scan the listener asks for
    /// offers it again.
    @ObservationIgnored private var offeredSplits: Set<String> = []
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    @ObservationIgnored private var appObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var followers: [Task<Void, Never>] = []
    @ObservationIgnored private let events = AsyncStream.makeStream(of: (DeviceVolume, VolumeEventStream.Batch).self)
    @ObservationIgnored private var isStopped = false

    init(session: StoreLibrarySession, uiState: UIStateViewModel?, lender: BackgroundWorkLender) {
        self.session = session
        self.uiState = uiState
        self.lender = lender
    }

    private var store: LibraryStore? { isStopped ? nil : session?.store }
    private var isManaged: Bool { session?.isManaged == true }

    // MARK: Opening and closing

    func start(_ access: StoreSourceAccess) async {
        guard let store else { return }
        // Before the sources are read: one added meanwhile is told of.
        let subscription = store.changes.subscribe()
        isAutomatic = (try? await session?.read { try $0.setting(Self.automaticKey) }) != .integer(0)
        await reloadSources()
        await take(access)
        guard !isStopped else {
            subscription.cancel()
            store.changes.unsubscribe(subscription)
            return
        }

        let stream = events.stream
        followers.append(Task { [weak self] in
            for await (volume, batch) in stream { self?.receive(batch, from: volume) }
        })
        followers.append(Task { [weak self] in
            await withTaskCancellationHandler {
                while let event = await subscription.next() {
                    guard let self else { break }
                    switch event {
                    case .batch(let batch):
                        if !batch.sources.isEmpty { await self.sourcesChanged() }
                        if !batch.tracksInserted.isEmpty, !self.isManaged, self.isAutomatic { await self.looseFoldersChanged() }
                    case .overflow:
                        await self.sourcesChanged()
                        if !self.isManaged, self.isAutomatic { await self.looseFoldersChanged() }
                    }
                }
            } onCancel: { subscription.cancel() }
            store.changes.unsubscribe(subscription)
        })
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.volumesChanged() }
            })
        }
        appObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.lookForLostFolders()
                self?.lookWithoutEvents()
            }
        }
        if isAutomatic { await beginWatching() }
    }

    func stop() async {
        guard !isStopped else { return }
        isStopped = true
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        observers = []
        if let appObserver { NotificationCenter.default.removeObserver(appObserver) }
        appObserver = nil
        endWatching()
        events.continuation.finish()
        let tasks = followers + running.values
        tasks.forEach { $0.cancel() }
        for task in tasks { await task.value }
        followers = []
        for waiting in waiters.values.flatMap({ $0 }) { waiting.resume(returning: Outcome()) }
        waiters = [:]
    }

    public func setAutomatic(_ enabled: Bool) async throws {
        guard enabled != isAutomatic, let session else { return }
        _ = try await session.write { try await $0.setSetting(Self.automaticKey, .integer(enabled ? 1 : 0)) }
        isAutomatic = enabled
        added = []
        if enabled {
            await beginWatching()
        } else {
            endWatching()
            for (unit, task) in running where !runningRequested.contains(unit) {
                task.cancel()
            }
        }
    }

    /// Copies in the library are watched too, once it makes them.
    func modeChosen() async {
        guard isAutomatic, isManaged else { return }
        endWatching()
        await beginWatching()
    }

    // MARK: Sources

    /// A source is being removed: what looks at it ends, unannounced.
    func leave(_ id: String) {
        let unit = Unit.source(id)
        leaving.insert(id)
        delays.removeValue(forKey: unit)?.cancel()
        firstNoted[unit] = nil
        pending[unit] = nil
        queue.removeAll { $0 == unit }
        waiters.removeValue(forKey: unit)?.forEach { $0.resume(returning: Outcome()) }
        running[unit]?.cancel()
    }

    /// Its removal failed.
    func follow(source id: String) {
        guard leaving.remove(id) != nil, isAutomatic else { return }
        note(.source(id), .all)
    }

    private func isLeaving(_ unit: Unit) -> Bool {
        if case .source(let id) = unit { leaving.contains(id) } else { false }
    }

    private func reloadSources() async {
        sourcesRound += 1
        let round = sourcesRound
        guard let rows = try? await session?.read({ try $0.syncSources() }), !isStopped, round > appliedSourcesRound else { return }
        appliedSourcesRound = round
        sources = rows
    }

    /// Added, removed, excluded or renamed anywhere in the app.
    private func sourcesChanged() async {
        func shape(_ sources: [SyncSource]) -> [String] { sources.map { "\($0.id)|\($0.path ?? "")|\($0.monitorPolicy)|\($0.status)" } }
        let before = shape(sources)
        await reloadSources()
        guard !isStopped, shape(sources) != before else { return }
        let known = Set(sources.map(\.id))
        roots = roots.filter { known.contains($0.key) }
        for source in sources where source.isFolder && roots[source.id] == nil {
            if let url = session?.sourceURL(source.id) {
                roots[source.id] = url
            } else if source.status == "available", let path = source.path {
                // An import records a source before it opens its folder.
                roots[source.id] = URL(fileURLWithPath: path, isDirectory: true)
            }
            if source.lastCheckedAt == nil { added.insert(source.id) }
        }
        added.formIntersection(known)
        if isAutomatic { await beginWatching() }
    }

    /// New loose files, NCM outputs or extracted video audio may live in a
    /// folder that is not watched yet.
    private func looseFoldersChanged() async {
        guard !isStopped, !isManaged, isAutomatic, let store else { return }
        guard let folders = try? await Task.detached(priority: .utility, operation: { try store.looseFileFolders() }).value else { return }
        guard !isStopped, !isManaged, isAutomatic, folders != knownLooseFolders else { return }
        await beginWatching()
    }

    private func volumesChanged() {
        Task {
            // Several disks of one drive report one after another.
            try? await Task.sleep(for: .seconds(1))
            await resolveSources()
            guard isAutomatic, !isStopped else { return }
            await beginWatching()
            note(.looseFiles, .all)
        }
    }

    /// The listener comes back to the app, maybe after putting a folder back
    /// or allowing access. Only its last place is asked about: a bookmark
    /// could connect to a server.
    private func lookForLostFolders() {
        let paths = sources.filter { $0.isFolder && roots[$0.id] == nil }.compactMap(\.path)
        guard !paths.isEmpty else { return }
        Task {
            let isBack = await Task.detached(priority: .utility) { paths.contains { (try? FileManager.default.contentsOfDirectory(atPath: $0)) != nil } }.value
            if isBack, !isStopped { volumesChanged() }
        }
    }

    /// Folders without events are looked at when the listener comes back,
    /// maybe from adding or removing files; events are asked for again too.
    private func lookWithoutEvents() {
        guard hasUnwatched, isAutomatic, !isStopped,
              ProcessInfo.processInfo.systemUptime - unwatchedLookedAt >= Self.unwatchedInterval else { return }
        unwatchedLookedAt = ProcessInfo.processInfo.systemUptime
        Task { await beginWatching() }
    }

    /// Looks for every source's folder again.
    private func resolveSources() async {
        let current = sources
        let access = await Task.detached(priority: .utility) { StoreSourceAccess.resolve(current) }.value
        await take(access)
    }

    /// Records which sources can be reached. One that came back is looked
    /// at whole before its songs play again.
    private func take(_ access: StoreSourceAccess) async {
        guard let store, let session else { return }
        for source in sources {
            guard let state = access.states[source.id] else { continue }
            let notice = UUID(uuidString: source.id)
            switch state {
            case .reachable(let url, let bookmark):
                if let id = notice, let root = access.roots[id], session.sourceURL(source.id) != url { session.openSource(id, root) }
                guard source.isFolder else { continue }
                let cameBack = source.status != "available"
                roots[source.id] = url
                guard cameBack || bookmark != nil || source.path != url.path else { continue }
                await attempt("source root") { try await store.setSourceRoot(source.id, url: url, bookmark: bookmark) }
                if cameBack {
                    if let notice { uiState?.dismissSidebarNotice(sourceID: notice) }
                    note(.source(source.id), .all, now: true)
                }
            case .offline, .denied:
                // A single file is judged by the look at loose files.
                guard source.isFolder else { continue }
                let isDenied = if case .denied = state { true } else { false }
                await lose(source, isDenied: isDenied)
            }
        }
        await reloadSources()
    }

    private func lose(_ source: SyncSource, isDenied: Bool) async {
        guard let store else { return }
        roots[source.id] = nil
        session?.openSources([], closing: [source.id])
        await attempt("source status") { try await store.markSourceUnavailable(source.id, isDenied: isDenied) }
        guard source.status == "available" else { return }
        uiState?.showSidebarNotice("来源文件夹“\(source.displayName)”暂时不可用", style: .warning, actionTitle: "处理来源",
                                   sourceID: UUID(uuidString: source.id), destination: .librarySettings(anchor: "library.source.\(source.id)"),
                                   isSticky: true)
    }

    // MARK: Watching

    /// One stream per disk over everything the library reads there, from
    /// where the last session stopped. A folder without a usable position
    /// is looked at whole.
    private func beginWatching() async {
        guard let store, isAutomatic else { return }
        struct Plan: Sendable {
            var roots: [DeviceVolume: [(unit: Unit, path: String)]] = [:]
            var folders: [DeviceVolume: Set<String>] = [:]
            var loose: [String: String] = [:]
            var rawLoose: Set<String> = []
            var lost: Set<String> = []
            var media: (eventID: UInt64?, historyUUID: String?, checkedAt: Int64?)?
            var isGone = false
        }
        // Before any folder is asked about: what changes from here on arrives.
        let current = FSEventsGetCurrentEventId()
        watchingRound += 1
        let round = watchingRound
        let folders = sources.filter { $0.isFolder && $0.monitorPolicy != "off" }.compactMap { source in roots[source.id].map { (source.id, $0) } }
        let lost = sources.filter { $0.isFolder && $0.monitorPolicy != "off" && roots[$0.id] == nil }.compactMap(\.path)
        let mediaRoot = isManaged ? session?.context.rootURL.appendingPathComponent("Media", isDirectory: true) : nil
        let plan = await Task.detached(priority: .utility) { () -> Plan in
            var plan = Plan()
            func add(_ unit: Unit, _ url: URL) {
                guard let volume = DeviceVolume(containing: url), let path = DeviceVolume.path(of: url) else { return }
                plan.roots[volume, default: []].append((unit, path))
                plan.folders[volume, default: []].insert(path)
            }
            for (id, url) in folders {
                if DeviceVolume(containing: url) == nil { plan.isGone = true }
                add(.source(id), url)
            }
            for path in lost {
                // The folder is not there to be asked; the one it was in is.
                let url = URL(fileURLWithPath: path), parent = url.deletingLastPathComponent()
                guard let volume = DeviceVolume(containing: parent), let above = DeviceVolume.path(of: parent) else { continue }
                let place = (above as NSString).appendingPathComponent(url.lastPathComponent)
                plan.lost.insert(place)
                plan.folders[volume, default: []].insert(place)
            }
            let rawLoose = (try? store.looseFileFolders()) ?? []
            plan.rawLoose = rawLoose
            for folder in rawLoose {
                guard let volume = DeviceVolume(containing: URL(fileURLWithPath: folder)), let path = DeviceVolume.path(of: URL(fileURLWithPath: folder)) else { continue }
                plan.loose[path] = folder
                plan.folders[volume, default: []].insert(path)
            }
            if let mediaRoot {
                add(.managedMedia, mediaRoot)
                plan.media = try? store.mediaCursor()
            }
            return plan
        }.value
        // A later call knows the sources better.
        guard !isStopped, isAutomatic, round == watchingRound else { return }
        watchedRoots = plan.roots
        looseFolders = plan.loose
        knownLooseFolders = plan.rawLoose
        lostFolders = plan.lost
        hasUnwatched = false
        let isFirst = watches.isEmpty

        for (volume, watch) in watches where plan.folders[volume] == nil {
            watch.stream.stop()
            watches[volume] = nil
        }
        for (volume, paths) in plan.folders {
            // A folder inside another needs no entry of its own.
            let top = paths.filter { path in !paths.contains { $0 != path && path.hasPrefix($0 + "/") } }.sorted()
            let existing = watches[volume]
            var since = existing?.lastEventID
            for (unit, _) in plan.roots[volume] ?? [] {
                if case .source(let id) = unit, added.contains(id) {
                    since = min(since ?? current, current)
                    continue
                }
                guard let start = position(of: unit, media: plan.media, on: volume) else {
                    if pending[unit]?.isAll != true { note(unit, .all, now: true) }
                    continue
                }
                since = min(since ?? start, start)
            }
            if let existing, existing.folders == top, since == existing.lastEventID { continue }
            watches[volume]?.stream.stop()
            watches[volume] = nil
            let continuation = events.continuation
            guard let stream = VolumeEventStream(volume: volume, folders: top, since: since, handler: { continuation.yield((volume, $0)) }) else {
                if volume.historyUUID == nil {
                    Log.info("[StoreSync] \(volume.mountPoint) gives no events", category: .library)
                } else {
                    Log.error("[StoreSync] events of \(top.count) folder(s) on \(volume.mountPoint) refused", category: .library)
                }
                hasUnwatched = true
                unwatchedLookedAt = ProcessInfo.processInfo.systemUptime
                for (unit, _) in plan.roots[volume] ?? [] { note(unit, .all, now: true) }
                if !isFirst { note(.looseFiles, .all, now: true) }
                continue
            }
            watches[volume] = Watch(stream: stream, folders: top, lastEventID: since ?? current)
        }
        if isFirst { note(.looseFiles, .all, now: true) }
        // A folder left since it was found: look where it is now.
        if plan.isGone { volumesChanged() }
    }

    private func endWatching() {
        for watch in watches.values { watch.stream.stop() }
        watches = [:]
        hasUnwatched = false
        let requested = Set(waiters.keys)
        for (unit, task) in delays where !requested.contains(unit) {
            task.cancel()
            delays[unit] = nil
            firstNoted[unit] = nil
        }
        pending = pending.filter { requested.contains($0.key) }
        queue.removeAll { !requested.contains($0) }
    }

    /// Where this folder's events go on from; nil when its history is gone,
    /// too old or was never kept.
    private func position(of unit: Unit, media: (eventID: UInt64?, historyUUID: String?, checkedAt: Int64?)?, on volume: DeviceVolume) -> UInt64? {
        let saved: (eventID: UInt64?, historyUUID: String?, checkedAt: Int64?)? = switch unit {
        case .source(let id): sources.first { $0.id == id }.map { ($0.lastEventID, $0.historyUUID, $0.lastCheckedAt) }
        case .managedMedia: media
        case .looseFiles: nil
        }
        guard let saved, let eventID = saved.eventID, let history = saved.historyUUID, history == volume.historyUUID,
              let checkedAt = saved.checkedAt, LibraryStore.nowMs() - checkedAt < Self.cursorLifetimeMs else { return nil }
        return eventID
    }

    private func receive(_ batch: VolumeEventStream.Batch, from volume: DeviceVolume) {
        guard !isStopped, watches[volume] != nil else { return }
        let reached = max(watches[volume]?.lastEventID ?? 0, batch.lastEventID)
        watches[volume]?.lastEventID = reached
        var dirty: [Unit: DirtyFolders] = [:]
        var rootMoved = false
        for event in batch.events {
            rootMoved = rootMoved || event.rootChanged || (event.concernsTree && lostFolders.contains(event.path))
            for (unit, path) in watchedRoots[volume] ?? [] { dirty[unit, default: DirtyFolders()].note(event, root: path) }
            if event.lostEvents {
                dirty[.looseFiles] = .all
            } else if let folder = looseFolders[event.isFolder ? event.path : (event.path as NSString).deletingLastPathComponent] {
                dirty[.looseFiles, default: DirtyFolders()].folders.insert(folder)
            }
        }
        for (unit, folders) in dirty where !folders.isEmpty { note(unit, folders) }
        if rootMoved { volumesChanged() }
        // Nothing happened while the app was closed: go on from here.
        if batch.historyDone, let store {
            let cursor = cursor(for: nil, on: volume)
            Task { await attempt("cursor") { try await store.saveSyncCursor(cursor) } }
        }
    }

    /// The disk's position, for `source` and every other source on it with
    /// nothing left to look at.
    private func cursor(for source: String?, on volume: DeviceVolume) -> SyncCursor {
        let settled = (watchedRoots[volume] ?? []).compactMap { entry -> String? in
            guard case .source(let id) = entry.unit, !added.contains(id) else { return nil }
            return id == source || (pending[entry.unit] == nil && running[entry.unit] == nil) ? id : nil
        }
        return SyncCursor(sourceIDs: settled, eventID: watches[volume]?.lastEventID, historyUUID: volume.historyUUID)
    }

    private func volume(of unit: Unit) -> DeviceVolume? {
        watchedRoots.first { $0.value.contains { $0.unit == unit } }?.key
    }

    // MARK: Looking

    /// Waits for a quiet moment: 1.5 s after the last event, 10 s at most.
    private func note(_ unit: Unit, _ dirty: DirtyFolders, now: Bool = false) {
        guard !isStopped, !isLeaving(unit) else { return }
        pending[unit, default: DirtyFolders()].merge(dirty)
        delays[unit]?.cancel()
        delays[unit] = nil
        let time = ProcessInfo.processInfo.systemUptime
        let first = firstNoted[unit] ?? time
        firstNoted[unit] = first
        let delay = now ? 0 : min(Self.debounce, first + Self.longestWait - time)
        guard delay > 0 else { enqueue(unit); return }
        delays[unit] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.enqueue(unit)
        }
    }

    /// Looks again at what an unfinished look left, e.g. once the disk has
    /// room again.
    func resumeUnfinished() {
        guard isAutomatic else { return }
        for unit in Array(pending.keys) where delays[unit] == nil && !queue.contains(unit) { enqueue(unit) }
    }

    /// An unfinished look keeps its folders: no other source on the disk
    /// moves the saved position past them, and the next look takes them.
    private func keep(_ unit: Unit, _ dirty: DirtyFolders, isRequested: Bool = false) {
        guard !isStopped, !isLeaving(unit), isAutomatic || isRequested || waiters[unit] != nil else { return }
        pending[unit, default: DirtyFolders()].merge(dirty)
    }

    private func enqueue(_ unit: Unit) {
        delays[unit]?.cancel()
        delays[unit] = nil
        firstNoted[unit] = nil
        if !queue.contains(unit) { queue.append(unit) }
        startNext()
    }

    /// Two units at a time, and never one of them twice.
    private func startNext() {
        while running.count < Self.maxRunning, !isStopped,
              let index = queue.firstIndex(where: { running[$0] == nil && waiters[$0] != nil }) ?? queue.firstIndex(where: { running[$0] == nil }) {
            let unit = queue.remove(at: index)
            let dirty = pending.removeValue(forKey: unit) ?? .all
            let waiting = waiters.removeValue(forKey: unit) ?? []
            let isRequested = !waiting.isEmpty
            if isRequested { runningRequested.insert(unit) }
            // Its own work, whoever asked: an import it finds takes its turn
            // among the library's operations.
            running[unit] = LibraryOperationCoordinator.outsideOperation {
                Task { [weak self] in
                    let outcome = await self?.look(at: unit, dirty, isRequested: isRequested) ?? Outcome()
                    waiting.forEach { $0.resume(returning: outcome) }
                    self?.running[unit] = nil
                    self?.runningRequested.remove(unit)
                    self?.startNext()
                }
            }
        }
    }

    private func look(at unit: Unit, _ dirty: DirtyFolders, isRequested: Bool) async -> Outcome {
        guard let store, let session else { return Outcome() }
        let volume = volume(of: unit)
        // Read before the folders are: what happens meanwhile comes again.
        let position = volume.flatMap { watches[$0]?.lastEventID }
        let questions = StoreImportQuestions(uiState: nil, isInteractive: false)
        let reader = StoreSyncReader(preparer: StoreImportPreparer(isManaged: isManaged, questions: questions))
        var outcome = Outcome()
        do {
            let roots = roots
            let plan = try await lender.withLease(domain: .sourceSync, priority: isRequested ? .userRequested : .upcoming, resources: [.disk]) {
                switch unit {
                case .source(let id): try await store.planSync(source: id, roots: roots, dirty: dirty, reader: reader)
                case .looseFiles: try await store.planLooseFiles(roots: roots, folders: dirty.isAll ? nil : dirty.folders, reader: reader)
                case .managedMedia: try await store.planManagedMedia(dirty: dirty, reader: reader)
                }
            }
            try Task.checkCancellation()
            let files = plan.newFiles.filter { isRequested || refusedFiles[$0.url.path] != $0.stat }
            var cursor: SyncCursor?
            if case .source(let id) = unit, let volume {
                if dirty.isAll { added.remove(id) }
                cursor = self.cursor(for: id, on: volume)
                cursor?.eventID = position
            }
            try await store.applySync(plan, cursor: files.isEmpty ? cursor : nil)
            outcome.missing = plan.missingCount
            outcome.skipped = plan.ignoredCount
            // Events tell of a new sheet; a whole look on its own does not
            // read every sheet of the source.
            let undivided = plan.splitCandidates.filter { isRequested || (!dirty.isAll && !offeredSplits.contains($0.file.url.path)) }
            if !undivided.isEmpty {
                offeredSplits.formUnion(undivided.map(\.file.url.path))
                outcome.splits = await session.importer?.offerSplits(undivided) ?? 0
            }
            if case .source(let id) = unit, !files.isEmpty {
                let summary = try await session.importer?.importFound(files, operations: session.operations)
                guard !isLeaving(unit) else { return Outcome() }
                outcome.newTracks = summary?.newTracks ?? 0
                for failure in summary?.failures ?? [] { refusedFiles[failure.url.path] = ImportFileStat.of(failure.url) }
                // Files that did not get their turn come again.
                if summary?.isComplete == true, let cursor { try await store.saveSyncCursor(cursor) }
                if let error = summary?.stoppedBy { throw error }
                if summary?.isComplete != true { keep(unit, dirty, isRequested: isRequested) }
                if summary?.failed ?? 0 > 0, summary?.newTracks == 0 {
                    Log.info("[StoreSync] \(summary?.failed ?? 0) file(s) of \(id) not imported", category: .library)
                }
            }
            if unit == .managedMedia, let volume { try await store.saveMediaCursor(eventID: position, historyUUID: volume.historyUUID) }
            if case .source(let id) = unit { failed.remove(id) }
            if plan.hasChanges || outcome.newTracks > 0 {
                Log.info("[StoreSync] \(unit): \(plan.changes.count) changed, \(outcome.missing) missing, \(outcome.newTracks) new", category: .library)
            }
            if !isRequested { announce(outcome, of: unit) }
        } catch is CancellationError {
            outcome.failed = true
            keep(unit, dirty, isRequested: isRequested)
        } catch where isLeaving(unit) {
            outcome.failed = true
        } catch let error as SyncError {
            outcome.failed = true
            if case .source(let id) = unit, let source = sources.first(where: { $0.id == id }) {
                await lose(source, isDenied: error == .rootUnreadable)
                await reloadSources()
                // Its last place is watched for its return.
                if isAutomatic, !isStopped { await beginWatching() }
            }
        } catch {
            outcome.failed = true
            keep(unit, dirty, isRequested: isRequested)
            session.noteStorageFailure(error)
            if case .source(let id) = unit { failed.insert(id) }
            Log.error("[StoreSync] \(unit) not looked at: \(error)", category: .library)
        }
        return outcome
    }

    private func announce(_ outcome: Outcome, of unit: Unit) {
        if outcome.newTracks > 0 {
            uiState?.showSidebarNotice("来源文件夹新增 \(outcome.newTracks) 首歌曲", duration: 4)
        } else if unit == .managedMedia, outcome.missing > 0 {
            uiState?.showSidebarNotice("资料库里有 \(outcome.missing) 首歌曲的音频文件不见了，放回原处即可恢复", style: .warning)
        }
    }

    // MARK: Asked for

    /// The whole source, now (设置、文件夹页的“重新扫描”).
    @discardableResult
    public func scan(_ id: String, folder: String? = nil) async -> Outcome {
        guard !isStopped, !scanning.contains(id), !leaving.contains(id) else { return Outcome() }
        scanning.insert(id)
        defer { scanning.remove(id) }
        await sourcesChanged()
        guard !isStopped, !leaving.contains(id), let source = sources.first(where: { $0.id == id }) else { return Outcome() }
        if source.isFolder, roots[id] == nil { await resolveSources() }
        guard !source.isFolder || roots[id] != nil else {
            uiState?.showSidebarNotice("找不到“\(source.displayName)”，请确认磁盘已连接", style: .warning)
            return Outcome(failed: true)
        }
        let outcome = await look(at: source.isFolder ? .source(id) : .looseFiles, folder.map { DirtyFolders(trees: [$0]) } ?? .all)
        guard !leaving.contains(id) else { return Outcome() }
        if source.isFolder { note(.looseFiles, .all, now: true) }
        if outcome.failed {
            if !isStopped { uiState?.showSidebarNotice("未能扫描“\(source.displayName)”", style: .warning) }
        } else if outcome.newTracks > 0 {
            uiState?.showSidebarNotice("新增 \(outcome.newTracks) 首歌曲")
        } else if outcome.missing > 0 {
            uiState?.showSidebarNotice("有 \(outcome.missing) 首歌曲的文件不见了", style: .warning)
        } else if outcome.splits == 0 {
            uiState?.showSidebarNotice(Self.nothingNew(skipped: outcome.skipped))
        }
        return outcome
    }

    private static func nothingNew(skipped: Int) -> String {
        skipped == 0 ? "没有新歌曲" : "没有新歌曲，已跳过 \(skipped) 首移除过的歌曲"
    }

    /// Every source, or a managed library's own files (“扫描资料库”).
    public func scanAll() async {
        guard !isStopped, !isScanningAll else { return }
        isScanningAll = true
        defer { isScanningAll = false }
        await sourcesChanged()
        guard !isStopped else { return }
        var total = Outcome()
        var unreached = 0
        func add(_ outcome: Outcome) {
            total.newTracks += outcome.newTracks
            total.missing += outcome.missing
            total.splits += outcome.splits
            total.skipped += outcome.skipped
            total.failed = total.failed || outcome.failed
        }
        if isManaged {
            add(await look(at: .managedMedia, .all))
        } else {
            let folders = sources.filter { $0.isFolder && !scanning.contains($0.id) }
            scanning.formUnion(folders.map(\.id))
            defer { scanning.subtract(folders.map(\.id)) }
            if folders.contains(where: { roots[$0.id] == nil }) { await resolveSources() }
            for source in folders {
                guard !leaving.contains(source.id) else { continue }
                guard roots[source.id] != nil else { unreached += 1; continue }
                let outcome = await look(at: .source(source.id), .all)
                scanning.remove(source.id)
                if !leaving.contains(source.id) { add(outcome) }
            }
            add(await look(at: .looseFiles, .all))
        }
        guard !isStopped else { return }
        if total.failed {
            uiState?.showSidebarNotice("未能扫描资料库", style: .warning)
        } else if total.newTracks > 0 {
            uiState?.showSidebarNotice("新增 \(total.newTracks) 首歌曲")
        } else if unreached > 0 {
            uiState?.showSidebarNotice("有 \(unreached) 个来源未连接", style: .warning)
        } else if total.missing > 0 {
            uiState?.showSidebarNotice("有 \(total.missing) 首歌曲的文件不见了", style: .warning)
        } else if total.splits == 0 {
            uiState?.showSidebarNotice(Self.nothingNew(skipped: total.skipped))
        }
    }

    private func look(at unit: Unit, _ dirty: DirtyFolders) async -> Outcome {
        await withCheckedContinuation { continuation in
            pending[unit, default: DirtyFolders()].merge(dirty)
            waiters[unit, default: []].append(continuation)
            enqueue(unit)
        }
    }

    public enum ReconnectError: Error {
        /// The folder is inside another source, or holds one.
        case overlaps(String)
    }

    public static let emptyFolderMessage = "继续使用它，原来的歌曲会显示为缺失，文件夹里的歌曲会作为新歌曲加入。"

    /// Whether a folder that is to stand in for a source's has none of the
    /// source's songs. Throws when it overlaps another source.
    public func lacksSongs(of id: String, at url: URL) async throws -> Bool {
        await sourcesChanged()
        guard let store, let session else { throw StoreLibrarySessionError.closed }
        let overlap = try await session.read { try $0.sourceOverlap(path: url.path) }
        let taken: [String] = switch overlap {
        case .inside(let other): other == id ? [] : [other]
        case .contains(let others): others.filter { $0 != id }
        case .none: []
        }
        if let first = taken.first {
            let name = sources.first(where: { $0.id == first })?.displayName ?? "其他来源"
            throw ReconnectError.overlaps(name)
        }
        let questions = StoreImportQuestions(uiState: nil, isInteractive: false)
        let reader = StoreSyncReader(preparer: StoreImportPreparer(isManaged: false, questions: questions))
        let plan = try await store.planSync(source: id, roots: roots.merging([id: url]) { _, new in new }, reader: reader)
        return plan.foundCount == 0 && plan.knownCount > 0
    }

    /// Points a folder source at `url` and scans it.
    public func reconnect(_ id: String, to url: URL) async throws {
        await sourcesChanged()
        guard let store, let session else { throw StoreLibrarySessionError.closed }
        try await store.setSourceRoot(id, url: url, bookmark: try? SystemBookmarkResolver().refreshBookmark(for: url))
        roots[id] = url
        session.openSources([(id, url)], closing: [])
        if let notice = UUID(uuidString: id) { uiState?.dismissSidebarNotice(sourceID: notice) }
        await reloadSources()
        await scan(id)
        if isAutomatic { await beginWatching() }
    }

    /// Points a source at the place its files are now.
    public func reconnect(_ id: String) async {
        await sourcesChanged()
        guard let session, let source = sources.first(where: { $0.id == id }) else { return }
        guard let url = await choose(isFolder: source.isFolder, for: source.displayName) else { return }
        do {
            guard source.isFolder else {
                let track = try await session.read { try $0.folderTracks(.source(id, folder: nil)).value.first?.id }
                if let track { _ = await relocate(track, to: url) }
                return
            }
            if try await lacksSongs(of: id, at: url) {
                guard await confirm("这个文件夹里没有“\(source.displayName)”的歌曲", Self.emptyFolderMessage, action: "仍然使用") else { return }
            }
            try await reconnect(id, to: url)
        } catch ReconnectError.overlaps(let name) {
            uiState?.showSidebarNotice("这个文件夹和来源“\(name)”重叠，请选择另一个文件夹", style: .warning)
        } catch {
            Log.error("[StoreSync] source not reconnected: \(error)", category: .library)
            uiState?.showSidebarNotice("未能重新连接“\(source.displayName)”", style: .warning)
        }
    }

    /// “重新定位音频文件…”: one song outside every folder source.
    public func relocate(track id: String) async {
        guard let url = await choose(isFolder: false, for: nil) else { return }
        await relocate(id, to: url)
    }

    public static func otherLengthTitle(_ url: URL) -> String { "“\(url.lastPathComponent)”和原来的歌曲时长不同" }
    public static let otherLengthMessage = "继续使用它，歌曲信息、喜欢和播放次数都会保留。"

    /// What playing a song from `url` changes. `foundCount` is 0 for a file
    /// of another length: ask first.
    public func relocation(of track: String, to url: URL) async throws -> SyncPlan {
        guard let store else { throw StoreLibrarySessionError.closed }
        let questions = StoreImportQuestions(uiState: nil, isInteractive: false)
        let reader = StoreSyncReader(preparer: StoreImportPreparer(isManaged: false, questions: questions))
        return try await store.planRelocation(track: track, to: url, roots: roots, reader: reader)
    }

    public func apply(_ plan: SyncPlan) async throws {
        guard let store else { throw StoreLibrarySessionError.closed }
        try await store.applySync(plan)
    }

    /// A client moved a song's file inside its sources: it plays from there.
    public func follow(_ track: String, to url: URL) async throws {
        try await apply(await relocation(of: track, to: url))
    }

    /// Looks at the files directly inside these folders, by source, without
    /// a notice.
    public func look(in folders: [String: Set<String>]) async {
        await sourcesChanged()
        for (source, folders) in folders.sorted(by: { $0.key < $1.key }) where sources.contains(where: { $0.id == source }) {
            _ = await look(at: .source(source), DirtyFolders(folders: folders))
        }
    }

    @discardableResult
    private func relocate(_ track: String, to url: URL) async -> Bool {
        do {
            let plan = try await relocation(of: track, to: url)
            if plan.foundCount == 0 {
                guard await confirm(Self.otherLengthTitle(url), Self.otherLengthMessage, action: "仍然使用") else { return false }
            }
            try await apply(plan)
            uiState?.showSidebarNotice("已重新定位歌曲")
            return true
        } catch {
            Log.error("[StoreSync] song not relocated: \(error)", category: .library)
            uiState?.showSidebarNotice("未能重新定位歌曲", style: .warning)
            return false
        }
    }

    private func choose(isFolder: Bool, for name: String?) async -> URL? {
        guard let window = NSApp.windowForDialogs else { return nil }
        let panel = NSOpenPanel()
        panel.title = isFolder ? "重新连接来源" : "选择音频文件"
        panel.message = name.map { "选择“\($0)”现在的位置。" } ?? "选择这首歌曲现在的音频文件。"
        panel.prompt = "选择"
        panel.canChooseFiles = !isFolder
        panel.canChooseDirectories = isFolder
        panel.allowsMultipleSelection = false
        if !isFolder { panel.allowedContentTypes = LibraryInitialImportSelection.contentTypes }
        return await panel.beginSheetModal(for: window) == .OK ? panel.url : nil
    }

    private func confirm(_ title: String, _ message: String, action: String) async -> Bool {
        guard let window = NSApp.windowForDialogs else { return false }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: "取消")
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
    }

    private func attempt(_ what: String, _ body: () async throws -> some Any) async {
        do { _ = try await body() } catch is CancellationError {} catch {
            Log.error("[StoreSync] \(what) not saved: \(error)", category: .library)
        }
    }
}
