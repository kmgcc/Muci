//
//  StoreLibrarySession.swift
//  kmgccc_player
//
//  A library session: one open `LibraryStore` (design §1.3, §11.4, §16.2).
//

import Foundation
import MuciAudio
import MuciBackgroundWork
import MuciFoundation
import MuciLibraryStore
import MuciModels
import PluginKit

public nonisolated enum StoreLibrarySessionError: LocalizedError, Equatable {
    case identityMismatch
    /// A Finder copy of another registered library (design §16.3): the user
    /// chooses "open as new" or "open the original".
    case copyNeedsDecision(original: String)
    case closed
    /// Local songs came before it was settled how to keep them.
    case modeUndecided

    public var errorDescription: String? {
        switch self {
        case .identityMismatch: "资料库的标识与资料库列表不一致。"
        case .copyNeedsDecision(let original): "这是 \(original) 的副本。"
        case .closed: "资料库已关闭。"
        case .modeUndecided: "请先选择音乐的存放方式。"
        }
    }
}

/// Runs blocking work away from the main thread; the caller only suspends.
public nonisolated func offMain<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result { try body() }) }
    }
}

/// Owns the open store for one generation. Every query goes through
/// `read`, which runs off the main thread and drops results from an older
/// generation (design §11.4).
@MainActor
public final class StoreLibrarySession {
    public let context: LibraryContext
    private let choices: ExternalPlaybackChoices
    public private(set) var store: LibraryStore?
    public private(set) var info: LibraryInfo?
    /// Player, coordinator, meter and lyrics model of this library.
    public private(set) var playback: StorePlaybackStack?
    /// The page shown and the sort choices.
    public private(set) var browse: LibraryBrowseModel?
    public private(set) var collections: LibraryCollectionsModel?
    public private(set) var thumbnails: LibraryThumbnails?
    public private(set) var home: StoreHomeModel?
    /// The song index; it follows the library by itself.
    public private(set) var search: LibrarySearch?
    /// Imports, rescans and source removals: one at a time, cancelled when
    /// the session ends.
    public let operations: LibraryOperationCoordinator
    /// Set once the window's state is there to show questions and results.
    public private(set) var importer: StoreImportService?
    /// Follows the library's files (design §12).
    public private(set) var sync: StoreSyncService?
    /// The music servers of this library.
    public private(set) var servers: StoreServerService?
    /// Keeps what those servers cannot store in step between devices.
    public private(set) var deviceSync: StoreDeviceSyncService?
    /// Their songs kept as files.
    public private(set) var downloads: StoreDownloadService?
    /// Everything this library does when there is time for it.
    public private(set) var work: StoreBackgroundWork?
    /// Owner of this library's deferrable work in the app's scheduler.
    private(set) var backgroundOwner: BackgroundWorkOwner?
    private weak var scheduler: BackgroundWorkScheduler?
    private var sourceAccess = StoreSourceAccess()
    private var fileOperationRetry: Task<Void, Never>?
    private var removingSources: [String: Int] = [:]
    private var recyclesDeletedSongs = false
    private var isClosing = false
    private var isClosed = false
    private var tasks: [Task<Void, Never>] = []
    /// Stops for the live queries started in this session (§11.4 step 1).
    private var liveQueryStops: [ObjectIdentifier: @Sendable () async -> Void] = [:]

    init(context: LibraryContext, choices: ExternalPlaybackChoices = ExternalPlaybackChoices()) {
        self.context = context
        self.choices = choices
        operations = LibraryOperationCoordinator(libraryID: context.id, sessionGeneration: context.generation)
    }

    /// What happens to the files of songs taken out of the library; nil when
    /// none of them has a file here. A song that cannot be read counts as
    /// having one. An indexed read: the question is on screen already.
    public func deletedSongFiles(_ choose: (LibraryStore) throws -> [String]) -> DeletedSongFiles? {
        if let store, (try? store.hasLocalFiles(tracks: choose(store))) == false { return nil }
        return capabilities.storesAudio ? .deleted : recyclesDeletedSongs ? .recycled : .kept
    }

    public var mode: MusicLibraryMode { info.flatMap { MusicLibraryMode(rawValue: $0.mode) } ?? .referenced }

    var onModeChosen: ((MusicLibraryMode) async -> Void)?

    /// How local songs are kept, before the first of them comes in.
    public func chooseMode(_ mode: MusicLibraryMode) async throws {
        try await write { try await $0.chooseMode(mode.rawValue) }
        info = try await read { try $0.libraryInfo() }
        await onModeChosen?(mode)
        await sync?.modeChosen()
    }

    public var capabilities: LibraryCapabilities { LibraryCapabilities(mode) }

    /// Whether there are places of its own to browse, or to add: folders or servers.
    public var hasMusicSources: Bool { capabilities.followsFolders || servers != nil }

    /// The library keeps its own copies; otherwise songs play in place.
    public var isManaged: Bool { mode == .managed }

    private func startServers(_ playback: StorePlaybackStack, uiState: UIStateViewModel, scheduler: BackgroundWorkScheduler,
                              owner: BackgroundWorkOwner) {
        let servers = StoreServerService(session: self, sources: playback.playbackService.remoteSources)
        self.servers = servers
        playback.currentTrack.onLyricsRead = { [weak servers] in servers?.findLyrics(for: $0) }
        playback.onSongsAdded = { [weak servers] in servers?.songsAdded() }
        playback.onRemoteSongArrived = { [weak self, weak servers] in
            servers?.songArrived($0, at: $1)
            self?.work?.alignment.songArrived($0, at: $1)
        }
        playback.remoteLoudness.stored = { [weak self] song in
            try? await self?.read { store in
                guard let target = try store.analysisTarget(server: song.source.rawValue, item: song.item),
                      case .current(let record) = try store.analysis(trackID: target.trackID, kind: RemoteLoudness.kind, currentVersion: RemoteLoudness.version)
                else { return nil }
                return try JSONDecoder().decode(LoudnessMeasurement.self, from: record.values)
            }
        }
        playback.remoteLoudness.store = { [weak self] song, measurement in
            Task {
                try? await self?.read { store in
                    guard let target = try store.analysisTarget(server: song.source.rawValue, item: song.item) else { return }
                    _ = try store.recordAnalysis(target.target, kind: RemoteLoudness.kind, algorithmVersion: RemoteLoudness.version,
                                                 values: JSONEncoder().encode(measurement))
                }
            }
        }
        let service = playback.playbackService
        let downloads = StoreDownloadService(session: self, sources: service.remoteSources, owner: owner, scheduler: scheduler,
                                             isPlaybackLoading: { [weak service] in service?.isLoadingRemoteAudio == true })
        self.downloads = downloads
        downloads.onFailure = { [weak uiState] in uiState?.noteFailedDownload($0) }
        downloads.onArrival = { [weak uiState] in uiState?.noteFinishedDownloads($0) }
        let deviceSync = StoreDeviceSyncService(session: self, servers: servers, owner: owner, scheduler: scheduler)
        self.deviceSync = deviceSync
        servers.onAnswer = { [weak downloads, weak deviceSync] in
            downloads?.wake()
            deviceSync?.wake()
        }
        servers.onSilence = { [weak service] in service?.sourceWentAway() }
        service.onSourceSilent = { [weak servers] in servers?.check($0) }
        service.onRemoteAudioOpened = { [weak servers] in servers?.songOpened($0, seconds: $1) }
        let cacheLimit = AppSettings.shared.serverSongCacheBytes
        track(Task {
            try? await offMain {
                RemoteAudioFiles.shared.load()
                RemoteAudioFiles.shared.setCacheLimit(cacheLimit)
            }
            await servers.start()
            await deviceSync.start()
            await downloads.start()
        })
    }

    /// The window is there to show questions and results, and the app's
    /// scheduler to admit background work.
    public func attach(uiState: UIStateViewModel, scheduler: BackgroundWorkScheduler, loudnessEnabled: Bool,
                looksUpOnline: Bool = true, offersServers: Bool = MusicServers.areOffered) {
        uiState.clearLibraryImportFailureReports()
        uiState.clearAlbumOrderingFailures()
        importer = StoreImportService(session: self, uiState: uiState)
        let owner = scheduler.makeLibraryOwner(libraryID: context.id)
        backgroundOwner = owner
        self.scheduler = scheduler
        scheduler.activateLibrary(owner)
        let sync = StoreSyncService(session: self, uiState: uiState, lender: scheduler.lender(owner: owner))
        self.sync = sync
        let access = sourceAccess
        sourceAccess = StoreSourceAccess()
        track(Task { await sync.start(access) })
        guard let playback else { return }
        let service = playback.playbackService
        service.onSongsSkipped = { [weak uiState] in uiState?.noteSkippedSongs($0) }
        if offersServers { startServers(playback, uiState: uiState, scheduler: scheduler, owner: owner) }
        let work = StoreBackgroundWork(session: self, playback: playback, owner: owner, scheduler: scheduler,
                                       looksUpOnline: looksUpOnline)
        work.enrichment.onAlbumOrdering = { [weak uiState] in uiState?.applyAlbumOrderingOutcome($0) }
        let enrichment = work.enrichment
        servers?.onIncompleteSongs = { [weak enrichment] ids in Task { await enrichment?.serverSongs(ids) } }
        servers?.onLyricsNotFound = { [weak enrichment] id in Task { await enrichment?.lookUpPlaying(id) } }
        self.work = work
        track(Task { await work.start(loudnessEnabled: loudnessEnabled) })
    }

    /// Slots of the app's scheduler for work done on this library's behalf.
    var lender: BackgroundWorkLender? { backgroundOwner.flatMap { scheduler?.lender(owner: $0) } }

    public var generation: UInt64 { context.generation }
    /// Names this session as the holder of the jobs it runs.
    let jobGeneration = UUID().uuidString
    public var isOpen: Bool { store != nil && !isClosed }

    /// Ends with the session: a page that forgets to stop its query does
    /// not keep a subscription to a closed store.
    func register<Value: Sendable>(_ query: LiveQuery<Value>) {
        liveQueryStops[ObjectIdentifier(query)] = { await query.stop() }
    }

    func unregister<Value: Sendable>(_ query: LiveQuery<Value>) {
        liveQueryStops[ObjectIdentifier(query)] = nil
    }

    /// Opens the database and takes the writer lease. Nothing of the App is
    /// touched yet, so a library that cannot be opened leaves the current
    /// one as it is.
    func open(registry: LibraryRegistryV2) async throws {
        guard store == nil else { return }
        let root = context.rootURL
        let (opened, sourceAccess) = try await offMain { () throws -> (OpenedLibrary, StoreSourceAccess) in
            let opened = try LibraryStore.openSession(at: root, registry: registry)
            // Bookmarks of source roots may wait on a slow volume.
            return (opened, StoreSourceAccess.resolve((try? opened.store.syncSources()) ?? []))
        }
        if case .copyOf(let original) = opened.identity {
            await Self.close(opened.store)
            throw StoreLibrarySessionError.copyNeedsDecision(original: original)
        }
        guard UUID(uuidString: opened.info.id) == context.id else {
            await Self.close(opened.store)
            throw StoreLibrarySessionError.identityMismatch
        }
        guard !isClosing else {
            await Self.close(opened.store)
            throw StoreLibrarySessionError.closed
        }
        store = opened.store
        info = opened.info
        self.sourceAccess = sourceAccess
        Log.info("[StoreSession] opened \(opened.info.displayName) (\(opened.info.mode)) identity=\(opened.identity) "
                 + "compensated=\(opened.compensation.completed.count + opened.compensation.failed.count)", category: .library)
    }

    /// Player, pages and search of the opened library.
    func load() async {
        guard let store, let info, playback == nil, !isClosing else { return }
        let playback = StorePlaybackStack(
            store: store, libraryRoot: context.rootURL, libraryID: info.id, instanceID: info.instanceID, sourceAccess: sourceAccess,
            choices: choices, readCurrentTrack: { [weak self] id in
                guard let self else { throw StoreLibrarySessionError.closed }
                return try await self.read { try $0.nowPlayingTrack(id) }
            })
        self.playback = playback
        await operations.keepRecords(in: store)
        track(playback.followChanges(of: store, session: self))
        let browse = LibraryBrowseModel(storage: .session(self))
        self.browse = browse
        collections = LibraryCollectionsModel(session: self)
        thumbnails = LibraryThumbnails(store: store)
        home = StoreHomeModel(session: self)
        openSearch(store, info)
        await browse.loadOrders()
        recyclesDeletedSongs = (try? await deletePolicy()) == .recycleSource
        track(Task { [weak self] in _ = await self?.carryOutFileOperations(includingTrash: false) })
    }

    /// The name shown; the folder keeps its own.
    func rename(_ name: String) async throws {
        try await write { try await $0.renameLibrary(name) }
        info = try await read { try $0.libraryInfo() }
    }

    /// What this library occupies and where.
    public func fileAreas() async -> LibraryFileAreas? {
        guard let info, let playback else { return nil }
        let isManaged = isManaged
        let bytes = isManaged ? 0 : (try? await read { try $0.librarySummary().value.bytes }) ?? 0
        return LibraryFileAreas(library: context.rootURL,
                                derived: LibraryDerivedData.root(libraryID: info.id, instanceID: info.instanceID),
                                caches: playback.cacheServices.storageLocations, externalAudioBytes: bytes)
    }

    /// Without its index search still finds titles, artists and albums.
    private func openSearch(_ store: LibraryStore, _ info: LibraryInfo) {
        let root = LibraryDerivedData.root(libraryID: info.id, instanceID: info.instanceID)
        do {
            try LibraryDerivedData.prepare(root)
        } catch {
            Log.error("[StoreSession] no place for the search index: \(error)", category: .library)
        }
        let search = LibrarySearch(store: store, url: LibraryDerivedData.searchIndexURL(in: root))
        self.search = search
        search.start()
    }

    /// Runs a query off the main thread. Throws `.closed` once the session
    /// ended, so a late caller never reads a closed pool.
    public func read<T: Sendable>(_ body: @escaping @Sendable (LibraryStore) throws -> T) async throws -> T {
        guard let store, !isClosed else { throw StoreLibrarySessionError.closed }
        do { return try await store.reading(body) } catch {
            noteStorageFailure(error)
            throw error
        }
    }

    /// Runs a command. Commands run on the store's writer, not the caller's thread.
    public func write<T: Sendable>(_ body: @escaping @Sendable (LibraryStore) async throws -> T) async throws -> T {
        guard let store, !isClosed else { throw StoreLibrarySessionError.closed }
        do { return try await body(store) } catch {
            noteStorageFailure(error)
            throw error
        }
    }

    // MARK: Storage failures (design §11.2)

    public enum StorageProblem: Equatable {
        /// No room on the library's disk; ends by itself once there is some.
        case noSpace
        /// The database file is broken: only a backup helps.
        case damaged
    }

    /// While set, background work of this library waits.
    public private(set) var storageProblem: StorageProblem? {
        didSet { if storageProblem != oldValue { onStorageProblem?(storageProblem) } }
    }
    public var onStorageProblem: ((StorageProblem?) -> Void)?
    public nonisolated static let storageNoticeKey = "library.storage"

    /// What must be free again before background work goes on.
    private nonisolated static let resumeBytes: Int64 = 256 << 20

    func noteStorageFailure(_ error: any Error) {
        guard !isClosing, storageProblem != .damaged else { return }
        if LibraryStoreError.isDamage(error) {
            Log.error("[StoreSession] database damaged: \(error)", category: .library)
            storageProblem = .damaged
        } else if storageProblem == nil, LibraryStoreError.isOutOfSpace(error) {
            Log.error("[StoreSession] no space left: \(error)", category: .library)
            storageProblem = .noSpace
            track(Task { [weak self, root = context.rootURL] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(30))
                    guard !Task.isCancelled, let self, self.storageProblem == .noSpace else { return }
                    guard await LibraryManager.offMainValue({ LibraryStore.availableBytes(at: root) }) >= Self.resumeBytes else { continue }
                    self.storageProblem = nil
                    self.sync?.resumeUnfinished()
                    return
                }
            })
        }
    }

    /// A list's tracks in its page's order, as the player queues them (playback snapshots).
    public func tracks(in scope: TrackScope) async throws -> [Track] {
        guard let playback else { throw StoreLibrarySessionError.closed }
        let ids = try await read { try $0.listedTrackIDs(scope) }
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

    /// One found again, with its access held open.
    func openSource(_ id: UUID, _ root: AuthorizedSourceRoot) { playback?.sourceRoots.set(root, for: id) }

    /// Where a source is now; nil while it cannot be reached.
    public func sourceURL(_ id: String) -> URL? {
        UUID(uuidString: id).flatMap { playback?.sourceRoots.snapshot()[$0]?.url }
    }

    func isRemovingSource(_ id: String) -> Bool {
        (removingSources[id] ?? 0) > 0
    }

    /// Removes emptied album and artist pages from the current selection and
    /// navigation history (playlists may legitimately remain empty).
    public func leaveEmptyPages(including extra: [BrowseSelection] = []) async {
        guard let browse, isOpen else { return }
        var seen = Set<BrowseSelection>()
        let candidates = (extra.filter { $0 == browse.selection } + [browse.selection] + browse.backStack + browse.forwardStack).filter { page in
            guard seen.insert(page).inserted else { return false }
            switch page {
            case .album, .artist: return true
            default: return false
            }
        }
        guard !candidates.isEmpty else { return }
        let emptied = try? await read { store in
            try candidates.filter { page in
                switch page {
                case .album(let id): try store.trackIDs(albums: [id]).isEmpty
                case .artist(let id): try store.trackIDs(artists: [id]).isEmpty
                default: false
                }
            }
        }
        if let emptied, !emptied.isEmpty { browse.forget(emptied) }
    }

    /// Takes a source out; its songs leave the library and the files stay.
    /// What still reads it ends first: the removal takes its turn behind a
    /// running import, and would otherwise wait for all of it.
    public func removeSource(_ id: String) async throws {
        guard let store else { throw StoreLibrarySessionError.closed }
        removingSources[id, default: 0] += 1
        importer?.stopReading(id)
        sync?.leave(id)
        let enrichment = work?.enrichment
        enrichment?.suspendWaits()
        var didSucceed = false
        defer {
            enrichment?.resumeWaits()
            if let count = removingSources[id] {
                if count <= 1 {
                    removingSources[id] = nil
                    if !didSucceed { sync?.follow(source: id) }
                } else {
                    removingSources[id] = count - 1
                }
            }
        }
        let path = try await read { try $0.sources().value.first { $0.id == id }?.lastKnownPath }
        try await operations.run(as: .other) {
            // An import that ended without songs drops its new source itself.
            do { _ = try await store.removeSource(id) } catch CommandError.notFound {}
        }
        didSucceed = true
        openSources([], closing: [id])
        importer?.forget(source: id, at: path)
        await leaveEmptyPages()
    }

    // MARK: Settings

    /// What deleting a song does with its in-place file (v1's default:
    /// nothing).
    public func deletePolicy() async throws -> ReferencedTrackDeletePolicy {
        try await read { try Self.deletePolicy(in: $0) }
    }

    nonisolated static func deletePolicy(in store: LibraryStore) throws -> ReferencedTrackDeletePolicy {
        guard case .text(let value)? = try store.setting("referencedTrackDeletePolicy") else { return .onlyLibrary }
        return ReferencedTrackDeletePolicy(rawValue: value) ?? .onlyLibrary
    }

    public func backsUpAutomatically() async throws -> Bool {
        try await read { try $0.setting(LibraryStore.automaticBackupKey) != .integer(0) }
    }

    public func setBacksUpAutomatically(_ enabled: Bool) async throws {
        _ = try await write { try await $0.setSetting(LibraryStore.automaticBackupKey, .integer(enabled ? 1 : 0)) }
        work?.backupSettingChanged()
    }

    public func setDeletePolicy(_ policy: ReferencedTrackDeletePolicy) async throws {
        _ = try await write { try await $0.setSetting("referencedTrackDeletePolicy", .text(policy.rawValue)) }
        recyclesDeletedSongs = policy == .recycleSource
    }

    /// Where automation may move and delete files without asking; nil when
    /// none was chosen or it is gone.
    public func trustedAudioRoot() async -> URL? {
        guard !isManaged else { return nil }
        let values = try? await read { try ($0.setting("trustedAudioRootBookmarkData"), $0.setting("trustedAudioRootPath")) }
        guard case .text(let path)? = values?.1 else { return nil }
        let bookmark: Data? = if case .data(let data)? = values?.0 { data } else { nil }
        return try? await offMain {
            let url = bookmark.flatMap { try? SystemBookmarkResolver().resolve($0).url } ?? URL(fileURLWithPath: path, isDirectory: true)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue,
                  !LibraryManager.isInTrash(url) else { return nil }
            return url.standardizedFileURL
        }
    }

    public func setTrustedAudioRoot(_ url: URL?) async throws {
        let bookmark = try await offMain { try url.map { try SystemBookmarkResolver().refreshBookmark(for: $0) } }
        try await write { store in
            _ = try await store.setSetting("trustedAudioRootBookmarkData", bookmark.map { .data($0) })
            _ = try await store.setSetting("trustedAudioRootPath", (url?.standardizedFileURL.path).map { .text($0) })
        }
    }

    // MARK: File operations (design §10.2)

    /// Deletes the managed files and trashes the in-place ones that
    /// commands queued. The playing song's file waits and is tried again.
    @discardableResult
    func carryOutFileOperations(includingTrash: Bool = true) async -> FileOperationRecovery? {
        fileOperationRetry?.cancel()
        fileOperationRetry = nil
        let inUse = InUseRegistry()
        if let playing = playback?.playerViewModel.currentTrack, case .managed(let path) = playing.playing.locator, path.hasPrefix("Media/") {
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

    func quiesce() async {
        fileOperationRetry?.cancel()
        fileOperationRetry = nil
        // Cancel and await session-scoped tasks (including sync.start and
        // work.start) before stopping services or revoking the scheduler owner.
        while !tasks.isEmpty {
            let running = tasks
            tasks.removeAll()
            running.forEach { $0.cancel() }
            for task in running { await task.value }
        }
        await deviceSync?.stop()
        await servers?.stop()
        await downloads?.stop()
        if let sync { await sync.stop() }
        if let work { await work.stop() }
        if let backgroundOwner { scheduler?.revoke(owner: backgroundOwner) }
        await operations.quiesceAndWait()
        let stops = liveQueryStops.values
        liveQueryStops.removeAll()
        for stop in stops { await stop() }
    }

    /// §11.4 steps 1, 3, 4: stop work, checkpoint, close, drop the lease.
    func close() async {
        guard !isClosing else { return }
        isClosing = true
        // Work that stops still puts its jobs back.
        await quiesce()
        isClosed = true
        if let playback {
            self.playback = nil
            await playback.close()
        }
        importer = nil
        sync = nil
        servers = nil
        deviceSync = nil
        downloads = nil
        work = nil
        home = nil
        browse = nil
        collections = nil
        if let search {
            self.search = nil
            await search.close()
        }
        if let thumbnails {
            self.thumbnails = nil
            await thumbnails.close()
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
}
