//
//  StoreLibrarySession.swift
//  kmgccc_player
//
//  A v2 library session: one open `LibraryStore` (design §1.3, §11.4, §16.2).
//

import Foundation
import MuciLibraryStore

/// `LibraryRegistry-v2.json` next to the v1 registry (design §16.1). The v1
/// registry stays read-only for v2 work so an older build still opens its
/// libraries.
nonisolated enum LibraryRegistryV2File {
    static func defaultURL() -> URL {
        MusicLibraryRegistryFile.defaultURL()
            .deletingLastPathComponent()
            .appendingPathComponent("LibraryRegistry-v2.json")
    }

    static func load() throws -> LibraryRegistryV2 {
        try LibraryRegistryV2.load(defaultURL())
    }

    /// The active entry when it is a v2 library, as a session context.
    static func activeContext(generation: UInt64 = 0) -> LibraryContext? {
        guard let registry = try? load(), let id = registry.activeLibraryID,
              let entry = registry.entries.first(where: { $0.id == id && $0.format == "v2" }) else { return nil }
        return context(for: entry, generation: generation)
    }

    static func context(for entry: LibraryRegistryV2.Entry, generation: UInt64) -> LibraryContext? {
        guard let id = UUID(uuidString: entry.id) else { return nil }
        let root = URL(fileURLWithPath: entry.path, isDirectory: true)
        // v2 entries carry the library's mode in the database, not the
        // registry; the session reads it on open.
        return LibraryContext(id: id, mode: .referenced, rootURL: root, rootBookmarkData: Data(),
                              generation: generation, format: .v2)
    }
}

nonisolated enum StoreLibrarySessionError: LocalizedError, Equatable {
    case identityMismatch
    /// A Finder copy of another registered library (design §16.3): the user
    /// chooses "open as new" or "open the original" (phase 5 UI).
    case copyNeedsDecision(original: String)
    case closed

    var errorDescription: String? {
        switch self {
        case .identityMismatch: "资料库的标识与注册表不一致"
        case .copyNeedsDecision(let original): "这是 \(original) 的副本，需要先决定作为新资料库打开还是打开原资料库"
        case .closed: "资料库已关闭"
        }
    }
}

/// Owns the open store for one generation. Every query goes through
/// `read`, which runs off the main thread and drops results from an older
/// generation (design §11.4).
@MainActor
final class StoreLibrarySession: LibrarySessionLifecycle {
    let context: LibraryContext
    private(set) var store: LibraryStore?
    private(set) var info: LibraryInfo?
    /// Player, coordinator, meter and lyrics model of this library.
    private(set) var playback: StorePlaybackStack?
    /// The page shown and the sort choices.
    private(set) var browse: LibraryBrowseModel?
    private(set) var collections: LibraryCollectionsModel?
    private(set) var thumbnails: LibraryThumbnails?
    private(set) var home: StoreHomeModel?
    /// Imports, rescans and source removals: one at a time, cancelled when
    /// the session ends.
    let operations: LibraryOperationCoordinator
    /// Set once the window's state is there to show questions and results.
    private(set) var importer: StoreImportService?
    private var fileOperationRetry: Task<Void, Never>?
    private var isClosed = false
    private var tasks: [Task<Void, Never>] = []
    /// Stops for the live queries started in this session (§11.4 step 1).
    private var liveQueryStops: [ObjectIdentifier: @Sendable () async -> Void] = [:]

    init(context: LibraryContext) {
        self.context = context
        operations = LibraryOperationCoordinator(libraryID: context.id, sessionGeneration: context.generation)
    }

    /// The library keeps its own copies; otherwise songs play in place.
    var isManaged: Bool { info?.mode == "managed" }

    func attach(uiState: UIStateViewModel) {
        importer = StoreImportService(session: self, uiState: uiState)
    }

    var generation: UInt64 { context.generation }
    var isOpen: Bool { store != nil && !isClosed }

    /// Ends with the session: a page that forgets to stop its query does
    /// not keep a subscription to a closed store.
    func register<Value: Sendable>(_ query: LiveQuery<Value>) {
        liveQueryStops[ObjectIdentifier(query)] = { await query.stop() }
    }

    func unregister<Value: Sendable>(_ query: LiveQuery<Value>) {
        liveQueryStops[ObjectIdentifier(query)] = nil
    }

    func load() async throws {
        guard store == nil else { return }
        let root = context.rootURL
        let (opened, sourceAccess) = try await Self.offMain { () throws -> (OpenedLibrary, StoreSourceAccess) in
            let opened = try LibraryStore.openSession(at: root, registry: (try? LibraryRegistryV2File.load()) ?? LibraryRegistryV2())
            // Bookmarks of source roots may wait on a slow volume.
            let roots = (try? opened.store.playbackSourceRoots()) ?? []
            return (opened, StoreSourceAccess.resolve(roots))
        }
        if case .copyOf(let original) = opened.identity {
            await Self.close(opened.store)
            throw StoreLibrarySessionError.copyNeedsDecision(original: original)
        }
        guard UUID(uuidString: opened.info.id) == context.id else {
            await Self.close(opened.store)
            throw StoreLibrarySessionError.identityMismatch
        }
        guard !isClosed else {
            await Self.close(opened.store)
            throw StoreLibrarySessionError.closed
        }
        store = opened.store
        info = opened.info
        let playback = StorePlaybackStack(
            store: opened.store, libraryRoot: root, instanceID: opened.info.instanceID, sourceAccess: sourceAccess,
            readCurrentTrack: { [weak self] id in
                guard let self else { throw StoreLibrarySessionError.closed }
                return try await self.read { try $0.nowPlayingTrack(id) }
            })
        self.playback = playback
        track(playback.followChanges(of: opened.store, session: self))
        let browse = LibraryBrowseModel(storage: .session(self))
        self.browse = browse
        collections = LibraryCollectionsModel(session: self)
        thumbnails = LibraryThumbnails(store: opened.store)
        home = StoreHomeModel(session: self)
        await browse.loadOrders()
        track(Task { [weak self] in _ = await self?.carryOutFileOperations(includingTrash: false) })
        if !sourceAccess.unavailable.isEmpty {
            Log.warning("[StoreSession] \(sourceAccess.unavailable.count) source root(s) unavailable", category: .library)
        }
        Log.info("[StoreSession] opened \(opened.info.displayName) (\(opened.info.mode)) identity=\(opened.identity) "
                 + "compensated=\(opened.compensation.completed.count + opened.compensation.failed.count)", category: .library)
    }

    /// Runs a query off the main thread. Throws `.closed` once the session
    /// ended, so a late caller never reads a closed pool.
    func read<T: Sendable>(_ body: @escaping @Sendable (LibraryStore) throws -> T) async throws -> T {
        guard let store, !isClosed else { throw StoreLibrarySessionError.closed }
        return try await store.reading(body)
    }

    /// Runs a command. Commands run on the store's writer, not the caller's thread.
    func write<T: Sendable>(_ body: @escaping @Sendable (LibraryStore) async throws -> T) async throws -> T {
        guard let store, !isClosed else { throw StoreLibrarySessionError.closed }
        return try await body(store)
    }

    /// A list's tracks as the player queues them (playback snapshots).
    func tracks(in scope: TrackScope) async throws -> [Track] {
        guard let playback else { throw StoreLibrarySessionError.closed }
        let ids = try await read { try $0.trackIDs(scope: scope, sort: .custom).value }
        return try await playback.tracks(ids, session: self)
    }

    // MARK: Sources

    /// Makes new sources playable at once, and drops removed ones.
    func openSources(_ added: [(id: String, url: URL)], closing removed: [String]) {
        guard let roots = playback?.sourceRoots else { return }
        for (id, url) in added {
            guard let id = UUID(uuidString: id) else { continue }
            roots.set(AuthorizedSourceRoot(url: url, scopeOwner: .none), for: id)
        }
        for id in removed.compactMap(UUID.init(uuidString:)) { roots.remove(sourceID: id) }
    }

    /// Where a source is now; nil while it cannot be reached.
    func sourceURL(_ id: String) -> URL? {
        UUID(uuidString: id).flatMap { playback?.sourceRoots.snapshot()[$0]?.url }
    }

    // MARK: Settings

    /// What deleting a song does with its in-place file (v1's default:
    /// nothing).
    func deletePolicy() async throws -> ReferencedTrackDeletePolicy {
        guard case .text(let value)? = try await read({ try $0.setting("referencedTrackDeletePolicy") }) else { return .onlyLibrary }
        return ReferencedTrackDeletePolicy(rawValue: value) ?? .onlyLibrary
    }

    func setDeletePolicy(_ policy: ReferencedTrackDeletePolicy) async throws {
        _ = try await write { try await $0.setSetting("referencedTrackDeletePolicy", .text(policy.rawValue)) }
    }

    // MARK: File operations (design §10.2)

    /// Deletes the managed files and trashes the in-place ones that
    /// commands queued. The playing song's file waits and is tried again.
    @discardableResult
    func carryOutFileOperations(includingTrash: Bool = true) async -> FileOperationRecovery? {
        fileOperationRetry?.cancel()
        fileOperationRetry = nil
        let inUse = InUseRegistry()
        if let playing = playback?.playerViewModel.currentTrack, case .managed(let path) = playing.mediaLocator, path.hasPrefix("Media/") {
            inUse.acquire(String(path.dropFirst("Media/".count)))
        }
        do {
            let result = try await read { try $0.runFileOperations(inUse: inUse, includingTrash: includingTrash) }
            if !result.conflicts.isEmpty || !result.failed.isEmpty {
                Log.warning("[StoreSession] file operations: \(result.conflicts.count) changed, \(result.failed.count) failed", category: .library)
            }
            if !result.waiting.isEmpty, !isClosed {
                fileOperationRetry = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(65))
                    guard !Task.isCancelled, let self else { return }
                    self.fileOperationRetry = nil
                    await self.carryOutFileOperations(includingTrash: false)
                }
            }
            return result
        } catch {
            Log.error("[StoreSession] file operations not carried out: \(error)", category: .library)
            return nil
        }
    }

    /// Session-scoped work; cancelled on quiesce (§11.4 step 1).
    func track(_ task: Task<Void, Never>) { tasks.append(task) }

    func flush() async throws {}

    func quiesce() async {
        await operations.quiesceAndWait()
        fileOperationRetry?.cancel()
        fileOperationRetry = nil
        let stops = liveQueryStops.values
        liveQueryStops.removeAll()
        for stop in stops { await stop() }
        let running = tasks
        tasks.removeAll()
        running.forEach { $0.cancel() }
        for task in running { await task.value }
    }

    /// §11.4 steps 1, 3, 4: stop work, checkpoint, close, drop the lease.
    func close() async {
        guard !isClosed else { return }
        isClosed = true
        await quiesce()
        if let playback {
            self.playback = nil
            await playback.close()
        }
        importer = nil
        home = nil
        browse = nil
        collections = nil
        if let thumbnails {
            self.thumbnails = nil
            await thumbnails.flush()
        }
        if let store {
            self.store = nil
            await Self.close(store)
        }
    }

    private static func close(_ store: LibraryStore) async {
        do { try await offMain { try store.close() } } catch {
            Log.error("[StoreSession] close failed: \(error)", category: .library)
        }
    }

    /// Opening may upgrade the schema and compensate file operations; none
    /// of it belongs on the main thread.
    private static func offMain<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result { try body() }) }
        }
    }
}
