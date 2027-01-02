//
//  StoreServerService.swift
//  kmgccc_player
//
//  The music servers of a library: signs in, picks the address that answers,
//  brings the list of songs into the library and keeps plays, likes and
//  playlists in step (ServerExchange).
//

import Foundation
import MelismaModel
import MuciBackgroundWork
import MuciFoundation
import MuciLibraryStore
import MuciLyrics
import MuciModels
import MusicSources
import Observation
import PluginKit

/// Why a server cannot be used now.
public nonisolated enum ServerProblem: Error, LocalizedError, Equatable {
    case unreachable, signIn, address, needsSecureAddress, incompleteAddress, otherAddress, notPermitted, otherServer, pluginOff, failed

    public var errorDescription: String? {
        switch self {
        case .unreachable: "暂时无法连接服务器"
        case .signIn: "账号或密码不正确"
        case .address: "这个地址没有返回音乐服务器的信息，请检查地址"
        case .needsSecureAddress: "公网地址需要使用 https"
        case .incompleteAddress: "请输入完整的服务器地址"
        case .otherAddress: "请检查备用地址"
        case .notPermitted: "当前账号没有权限读取曲库"
        case .otherServer: "这个地址的歌曲与之前的不同，请确认是同一台服务器"
        case .pluginOff: "插件已停用"
        case .failed: "未能读取服务器的内容"
        }
    }

    /// Beside the fields of a server, with what to look at next.
    public var formDescription: String {
        self == .unreachable ? "暂时无法连接服务器，请检查地址，并确认服务器正在运行" : localizedDescription
    }

    public init(_ error: any Error) {
        self = switch error {
        case let error as ServerProblem: error
        case SourceError.timedOut, SourceError.unreachable: .unreachable
        case SourceError.signIn: .signIn
        case SourceError.setup, SourceError.hostNotAllowed: .address
        case SourceError.needsSecureAddress: .needsSecureAddress
        case SourceError.notPermitted: .notPermitted
        default: .failed
        }
    }
}

@MainActor
@Observable
public final class StoreServerService {
    public struct State: Equatable {
        public var isConnecting = false
        /// Songs read so far while the list is on its way.
        public var songsRead: Int?
        public var problem: ServerProblem?
        var report: ServerReport?

        public nonisolated init(
            isConnecting: Bool = false,
            songsRead: Int? = nil,
            problem: ServerProblem? = nil,
            report: ServerReport? = nil
        ) {
            self.isConnecting = isConnecting
            self.songsRead = songsRead
            self.problem = problem
            self.report = report
        }
        public var isBusy: Bool { isConnecting || songsRead != nil }
        /// As the server called itself when it last answered.
        public var isNavidrome: Bool { report?.name.lowercased() == "navidrome" }
    }

    /// The list is read again after this long, with the next connection.
    nonisolated static let refreshInterval: Duration = .seconds(6 * 3600)
    /// How often a server is asked for likes and playlists changed there.
    nonisolated static let exchangeInterval: Duration = .seconds(15 * 60)
    private static let pageTimeout: Duration = .seconds(60)

    public private(set) var states: [String: State] = [:]
    @ObservationIgnored var onAnswer: (() -> Void)?
    @ObservationIgnored var onSilence: (() -> Void)?
    /// Songs that lack lyrics or a cover after their server was asked for its covers.
    @ObservationIgnored var onIncompleteSongs: (([String]) -> Void)?
    /// A server's song about to be heard, for which no server has lyrics.
    @ObservationIgnored var onLyricsNotFound: ((String) -> Void)?
    /// Servers that did not answer are tried again, less and less often.
    @ObservationIgnored private var retrying: [String: (task: Task<Void, Never>, delay: Duration, isWaiting: Bool)] = [:]
    private static let retryDelays: ClosedRange<Duration> = .seconds(60) ... .seconds(15 * 60)
    @ObservationIgnored private weak var session: StoreLibrarySession?
    @ObservationIgnored private let sources: RemoteSourceRegistry
    @ObservationIgnored private let passwords: ServerPasswords
    @ObservationIgnored private let plugins: MusicPlugins
    @ObservationIgnored private var running: [String: Task<Void, Never>] = [:]
    /// When each server's list of songs was last read to its end. Without an
    /// entry it is still to be read, however often that has failed.
    @ObservationIgnored private var songsReadAt: [String: Date] = [:]
    @ObservationIgnored private let songsLast: Duration
    /// Covers on their way, beside everything else a server does.
    @ObservationIgnored private var covering: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var findingLyrics: [String: Task<Void, Never>] = [:]
    /// Covers and lyrics no server has, and songs already compared.
    @ObservationIgnored private var missingCovers: Set<String> = []
    @ObservationIgnored private var askedLyrics: Set<String> = []
    @ObservationIgnored private var compared: Set<RemoteTrackID> = []
    @ObservationIgnored private var comparing: Task<Void, Never>?
    @ObservationIgnored private var exchanging: [String: Task<Void, Never>] = [:]
    /// Asked for while a round was under way.
    @ObservationIgnored private var nextExchange: [String: ServerExchange.Scope] = [:]
    @ObservationIgnored private var following: [Task<Void, Never>] = []
    @ObservationIgnored private var networkObserver: UUID?
    @ObservationIgnored private var isStopped = false

    init(session: StoreLibrarySession, sources: RemoteSourceRegistry, passwords: ServerPasswords = ServerPasswords(),
         plugins: MusicPlugins = .shared, songsLast: Duration = StoreServerService.refreshInterval) {
        self.session = session
        self.songsLast = songsLast
        self.sources = sources
        self.passwords = passwords
        self.plugins = plugins
    }

    func start() async {
        guard let servers = try? await session?.read({ try $0.serverOverviews().value }), !isStopped else { return }
        for item in servers {
            songsReadAt[item.id] = item.indexedAt.map { Date(timeIntervalSince1970: Double($0) / 1000) }
            connect(item.server, readsSongs: false)
        }
        networkObserver = SystemConditionMonitor.shared.addObserver { [weak self] event in
            guard case .network = event, SystemConditionMonitor.shared.network.isAvailable else { return }
            self?.networkChanged()
        }
        followChanges()
        songsAdded()
    }

    func stop() async {
        isStopped = true
        if let networkObserver { SystemConditionMonitor.shared.removeObserver(networkObserver) }
        networkObserver = nil
        nextExchange = [:]
        retrying.values.forEach { $0.task.cancel() }
        retrying = [:]
        let tasks = following + Array(running.values) + exchanging.values + covering.values + findingLyrics.values + [comparing].compactMap { $0 }
        tasks.forEach { $0.cancel() }
        for task in tasks { await task.value }
    }

    /// Another network may lead to the server over another address, or again.
    private func networkChanged() {
        for id in states.keys where running[id] == nil {
            stopRetrying(id)
            refresh(id, readsSongs: states[id]?.problem == .unreachable)
        }
    }

    // MARK: Adding and changing

    /// Signs in without keeping anything, before a library is there to add to.
    public static func verify(_ server: ServerRecord, password: String, plugins: MusicPlugins = .shared) async throws -> PendingServer {
        guard let plugin = plugins.enabled(server.pluginID) else { throw ServerProblem.pluginOff }
        let report = try await check(connection(server), plugin: plugin, password: password)
        var server = server
        if server.displayName.isEmpty { server.displayName = report?.name ?? plugin.descriptor.name }
        return PendingServer(record: server, password: password)
    }

    public func verify(_ server: ServerRecord, password: String) async throws -> PendingServer {
        try await Self.verify(server, password: password, plugins: plugins)
    }

    /// Adds a server that `verify` found in order.
    public func add(_ pending: PendingServer) async throws {
        let server = pending.record
        guard let session, !isStopped else { throw StoreLibrarySessionError.closed }
        try await savePassword(pending.password, for: server.id)
        do { try await session.write { try await $0.saveServer(server) } } catch {
            await removePassword(server.id)
            throw error
        }
        try register(server)
        refresh(server.id, readsSongs: true)
    }

    /// `password`: nil keeps the one in the keychain.
    public func change(_ server: ServerRecord, password: String?) async throws {
        let passwords = passwords, id = server.id
        guard let plugin = plugins.enabled(server.pluginID) else { throw ServerProblem.pluginOff }
        let current = if let password { password } else { try await offMain { try passwords.read(id) } }
        _ = try await Self.check(Self.connection(server), plugin: plugin, password: current)
        guard let session, !isStopped else { throw StoreLibrarySessionError.closed }
        await cancel(id)
        if let password { try await savePassword(password, for: id) }
        try await session.write { try await $0.saveServer(server) }
        try register(server)
        refresh(id, readsSongs: true)
    }

    /// Turned off, its servers rest and their songs stay; on again, they
    /// connect as they were.
    public func pluginChanged(_ pluginID: String) async {
        guard let servers = try? await session?.read({ try $0.servers() }), !isStopped else { return }
        for server in servers where server.pluginID == pluginID {
            await cancel(server.id)
            guard !isStopped else { return }
            if plugins.isEnabled(pluginID) {
                connect(server, readsSongs: false)
            } else {
                sources.disconnect(SourceInstanceID(server.id))
                states[server.id] = State(problem: .pluginOff)
            }
        }
    }

    public func remove(_ id: String) async throws {
        guard let session else { throw StoreLibrarySessionError.closed }
        await cancel(id)
        try await session.write { try await $0.removeServer(id) }
        sources.disconnect(SourceInstanceID(id))
        RemoteAudioFiles.shared.drop(server: SourceInstanceID(id))
        states[id] = nil
        songsReadAt[id] = nil
        await removePassword(id)
        await session.leaveEmptyPages()
    }

    /// How songs can be streamed, from what the servers offer.
    public var qualities: [StreamQuality] {
        _ = states
        return sources.qualities
    }

    /// What can be done with this server, and why not.
    public func status(of operation: PluginOperation, on id: String) -> OperationStatus? {
        sources[SourceInstanceID(id)]?.plugin.status(of: operation)
    }

    /// Servers a new playlist can be kept on.
    public var playlistServers: [PlaylistServer] {
        guard let known = try? session?.store?.servers() else { return [] }
        return known.filter { states[$0.id] != nil && status(of: .editPlaylist, on: $0.id).map { $0.availability != .unavailable } ?? false }
            .map { PlaylistServer(id: $0.id, name: $0.displayName, isEditable: true) }
    }

    // MARK: Connecting

    private nonisolated static func connection(_ server: ServerRecord) -> SourceConnection {
        SourceConnection(id: SourceInstanceID(server.id), pluginID: server.pluginID, account: server.account, routes: server.routes)
    }

    private func connect(_ server: ServerRecord, readsSongs: Bool) {
        do {
            try register(server)
            refresh(server.id, readsSongs: readsSongs)
        } catch {
            Log.warning("[Servers] not connected: \(error)", category: .library)
            states[server.id] = State(problem: ServerProblem(error))
        }
    }

    private func register(_ server: ServerRecord) throws {
        guard let plugin = plugins.enabled(server.pluginID) else { throw ServerProblem.pluginOff }
        let passwords = passwords, id = server.id
        try sources.connect(Self.connection(server), plugin: plugin) { try await offMain { try passwords.read(id) } }
        states[id] = State()
    }

    private nonisolated static func check(_ connection: SourceConnection, plugin: any MuciPlugin, password: String) async throws -> ServerReport? {
        let transport = SourceTransport(connection, plugin: plugin) { password }
        return try await connect(RemoteSourceRegistry.Source(plugin: PluginInstance(plugin, host: transport), transport: transport))
    }

    /// The first address that answers is used. Trouble that another address
    /// would not cure, such as a wrong password, ends the search.
    private nonisolated static func connect(_ source: RemoteSourceRegistry.Source) async throws -> ServerReport? {
        var problem = ServerProblem.address
        for (index, route) in source.transport.connection.routes.enumerated() {
            try Task.checkCancellation()
            source.transport.use(route)
            do { return try await source.plugin.connect() } catch {
                if error is CancellationError { throw error }
                let found = ServerProblem(error)
                if index == 0 || found != .unreachable { problem = found }
                guard [.unreachable, .address, .needsSecureAddress].contains(found) else { throw found }
            }
        }
        throw problem
    }

    // MARK: Songs

    /// Playback got no answer. Asks once more, so that its songs are passed
    /// over only while the server really is away.
    func check(_ source: SourceInstanceID) { refresh(source.rawValue, readsSongs: false, quietly: true) }

    /// Somebody looks at a server that did not answer, and should see it come back.
    public func checkAgain(_ id: String) {
        if states[id]?.problem == .unreachable { refresh(id, readsSongs: false, quietly: true) }
    }

    private func retryLater(_ id: String) {
        // Others asked in the meantime; that does not make its turn come later.
        guard !isStopped, retrying[id]?.isWaiting != true else { return }
        let delay = retrying[id].map { min($0.delay * 2, Self.retryDelays.upperBound) } ?? Self.retryDelays.lowerBound
        retrying[id]?.task.cancel()
        retrying[id] = (Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.retrying[id]?.isWaiting = false
            guard SystemConditionMonitor.shared.network.isAvailable else { return self.retryLater(id) }
            self.refresh(id, readsSongs: false, quietly: true)
        }, delay, true)
    }

    private func stopRetrying(_ id: String) { retrying.removeValue(forKey: id)?.task.cancel() }

    private func needsSongs(_ id: String) -> Bool {
        songsReadAt[id].map { Date.now.timeIntervalSince($0) >= Double(songsLast.components.seconds) } ?? true
    }

    /// Connects again and reads the list of songs if asked to, if it is old
    /// or if it was not read to its end. `quietly`: what the listener sees
    /// changes only with the answer.
    public func refresh(_ id: String, readsSongs: Bool, quietly: Bool = false) {
        if readsSongs { songsReadAt[id] = nil }
        guard !isStopped, running[id] == nil, let source = sources[SourceInstanceID(id)] else { return }
        // Asked only whether it is there, and nothing was wrong.
        let isCheck = quietly && states[id]?.problem == nil
        if !quietly {
            states[id, default: State()].isConnecting = true
            states[id]?.problem = nil
        }
        running[id] = Task { [weak self] in
            var hasReadSongs = false
            do {
                let report = try await Self.connect(source)
                self?.states[id]?.report = report
                if let report { self?.sources.setQualities(report.qualities, of: SourceInstanceID(id)) }
                self?.states[id]?.isConnecting = false
                self?.states[id]?.problem = nil
                self?.sources.setAnswering(true, SourceInstanceID(id))
                self?.onAnswer?()
                if self?.needsSongs(id) == true {
                    try await self?.readSongs(of: id, from: source.plugin)
                    self?.songsReadAt[id] = .now
                    hasReadSongs = true
                }
                // Not before the list is here: a server that breaks off in
                // the middle of it is asked less and less often as well.
                self?.stopRetrying(id)
            } catch is CancellationError {
            } catch {
                Log.warning("[Servers] refresh failed: \(error)", category: .library)
                let problem = ServerProblem(error)
                self?.states[id]?.problem = problem
                if [.unreachable, .signIn, .address].contains(problem) {
                    self?.sources.setAnswering(false, SourceInstanceID(id))
                    self?.onSilence?()
                }
                if problem == .unreachable { self?.retryLater(id) } else { self?.stopRetrying(id) }
            }
            self?.states[id]?.isConnecting = false
            self?.states[id]?.songsRead = nil
            self?.running[id] = nil
            guard !Task.isCancelled, let self, self.states[id]?.problem == nil, !isCheck || hasReadSongs else { return }
            self.fetchCovers(from: id)
            self.exchange(id, .init(readsServer: true, listIsFresh: hasReadSongs), isConnected: true)
            self.session?.playback?.currentTrack.askForLyrics()
        }
    }

    private func cancel(_ id: String) async {
        nextExchange[id] = nil
        stopRetrying(id)
        for task in [running[id], covering[id], exchanging[id]].compactMap({ $0 }) {
            task.cancel()
            await task.value
        }
    }

    /// Pages are counted from the start of the list, so a song removed there
    /// while it is read moves others past the next page. Only what two
    /// readings in a row lack counts as gone.
    private func readSongs(of id: String, from plugin: PluginInstance) async throws {
        states[id]?.songsRead = 0
        var listed = try await readList(of: id, from: plugin)
        let first = listed, removesGone = AppSettings.shared.removesGoneServerSongs
        if try await session?.read({ try $0.lacksServerSongs(id, listed: first, removesGone: removesGone) }) == true {
            let again = try await readList(of: id, from: plugin)
            // An empty list confirms nothing, and takes nothing away.
            listed = again.isEmpty ? [] : first.union(again)
        }
        let all = listed
        try await session?.write { store in
            try await store.finishServerCatalog(id, listed: all, removesGone: removesGone)
        }
        try await mergeVersions(of: [id])
    }

    /// Brings every page of the list into the library and returns its songs.
    private func readList(of id: String, from plugin: PluginInstance) async throws -> Set<String> {
        var next: Int? = 0
        var listed: Set<String> = []
        while let offset = next {
            let page = try await plugin.run(.browse, with: \.catalog, timeout: Self.pageTimeout) { try await $0.tracks(matching: nil, from: offset) }
            try Task.checkCancellation()
            guard let session else { throw CancellationError() }
            let items = page.items, known = listed.count
            listed.formUnion(items.map(\.id))
            // A server that keeps sending the same page has no more.
            guard items.isEmpty || listed.count > known else { break }
            if offset == 0, !items.isEmpty {
                let ids = items.map(\.id)
                if try await session.read({ try $0.isForeignCatalog(ids, server: id) }) { throw ServerProblem.otherServer }
            }
            try await session.write { _ = try await $0.putServerSongs(items.map { ServerSong($0) }, server: id) }
            // A cached song that was replaced on the server is fetched anew.
            try await offMain {
                for item in items { RemoteAudioFiles.shared.check(RemoteTrackID(source: SourceInstanceID(id), item: item.id), listedBytes: item.file.bytes ?? 0) }
            }
            let read = max(states[id]?.songsRead ?? 0, listed.count)
            states[id]?.songsRead = read
            next = page.next
        }
        return listed
    }

    // MARK: Plays, likes and playlists

    /// What changes here is sent soon after; what changed there is asked for
    /// now and then.
    private func followChanges() {
        guard following.isEmpty, let store = session?.store else { return }
        let subscription = store.changes.subscribe()
        following.append(Task { [weak self] in
            var sending: Task<Void, Never>?
            await withTaskCancellationHandler {
                while let event = await subscription.next() {
                    if case .batch(let batch) = event, batch.stats.isEmpty, !batch.history, batch.playlists.isEmpty, batch.playlistEntries.isEmpty { continue }
                    sending?.cancel()
                    sending = Task {
                        try? await Task.sleep(for: .seconds(1))
                        if !Task.isCancelled { await self?.sendChanges() }
                    }
                }
            } onCancel: { subscription.cancel() }
            sending?.cancel()
        })
        following.append(Task { [weak self] in
            while (try? await Task.sleep(for: Self.exchangeInterval)) != nil {
                guard let self else { return }
                for id in self.states.keys where self.states[id]?.problem != .pluginOff { self.refresh(id, readsSongs: false) }
            }
        })
    }

    private func sendChanges() async {
        for id in states.keys where (try? await session?.read({ try $0.hasServerChanges(id) })) == true { exchange(id, .init()) }
    }

    /// One round at a time for each server. While it connects or its songs
    /// are read there is no need for one: it follows.
    private func exchange(_ id: String, _ scope: ServerExchange.Scope, isConnected: Bool = false) {
        guard !isStopped, running[id] == nil, let source = sources[SourceInstanceID(id)], let session else { return }
        guard exchanging[id] == nil else {
            nextExchange[id, default: scope].formUnion(scope)
            return
        }
        exchanging[id] = Task { [weak self] in
            var needsList = false
            do {
                // Also finds the address that answers on another network.
                if !isConnected { _ = try await Self.connect(source) }
                needsList = try await ServerExchange(server: id, plugin: source.plugin, session: session).run(scope)
            } catch is CancellationError {
            } catch { Log.warning("[Servers] not exchanged: \(error)", category: .library) }
            self?.exchanging[id] = nil
            guard !Task.isCancelled, let self else { return }
            if needsList {
                self.nextExchange[id] = nil
                self.refresh(id, readsSongs: true)
            } else if let next = self.nextExchange.removeValue(forKey: id) {
                self.exchange(id, next)
            }
        }
    }

    /// Songs the server finds for `text` join the library, those added since
    /// its list was last read included. Trouble leaves the library as it is.
    func findSongs(matching text: String, on id: String) async {
        guard !isStopped, running[id] == nil, let plugin = sources[SourceInstanceID(id)]?.plugin else { return }
        do {
            let page = try await plugin.run(.browse, with: \.catalog) { try await $0.tracks(matching: text, from: 0) }
            try Task.checkCancellation()
            guard !page.items.isEmpty, !isStopped else { return }
            try await session?.write { _ = try await $0.putServerSongs(page.items.map { ServerSong($0) }, server: id) }
        } catch {
            if !(error is CancellationError) { Log.warning("[Servers] search failed: \(error)", category: .library) }
        }
    }

    // MARK: Covers

    private nonisolated static let coverSize = 1200

    /// Songs without a cover get the server's, one request for each album.
    private func fetchCovers(from id: String) {
        guard !isStopped, covering[id] == nil, let source = sources[SourceInstanceID(id)] else { return }
        covering[id] = Task { [weak self] in
            defer { self?.covering[id] = nil }
            guard let wanted = try? await self?.session?.read({ try $0.missingServerArtwork(id) }) else { return }
            for cover in wanted {
                guard !Task.isCancelled, let self, let session = self.session else { return }
                let key = id + "/" + cover.id
                guard !self.missingCovers.contains(key) else { continue }
                do {
                    guard let data = try await Self.cover(cover.id, from: source) else {
                        self.missingCovers.insert(key)
                        continue
                    }
                    let hash = try await session.read { try $0.storeArtwork(data: data, ext: TrackEditValues.imageExtension(data)) }
                    try await session.write { try await $0.fillServerArtwork(cover.trackIDs, hash: hash, server: id) }
                } catch {
                    if error is CancellationError || Task.isCancelled { return }
                    Log.warning("[Servers] cover not fetched: \(error)", category: .library)
                    // Without the server the next ones would fail as well.
                    guard error is SourceError, ![.unreachable, .signIn].contains(ServerProblem(error)) else { return }
                    self.missingCovers.insert(key)
                }
            }
            guard !Task.isCancelled, let self, !self.isStopped,
                  let incomplete = try? await self.session?.read({ try $0.incompleteServerSongs(id) }), !incomplete.isEmpty else { return }
            self.onIncompleteSongs?(incomplete)
        }
    }

    /// `nil`: the server has no picture under this ID.
    /// Waits for the server's cover of a song that has none. `false`: it
    /// cannot be fetched now, and the song is not to get another meanwhile.
    func settleCover(of track: String) async throws -> Bool {
        guard !isStopped, let session else { return false }
        for item in try await session.read({ try $0.serverItems(of: track) }) where item.artworkID != nil {
            fetchCovers(from: item.serverID)
            await covering[item.serverID]?.value
            try Task.checkCancellation()
            let wanted = try await session.read { try $0.missingServerArtwork(item.serverID).first { $0.trackIDs.contains(track) } }
            if let wanted, !missingCovers.contains(item.serverID + "/" + wanted.id) { return false }
        }
        return true
    }

    private nonisolated static func cover(_ id: String, from source: RemoteSourceRegistry.Source) async throws -> Data? {
        let size = coverSize
        let request = try await source.plugin.run(.artwork, with: \.artwork) { try await $0.artwork(id, size: size) }
        let answer = try await source.transport.send(request)
        // Some servers answer with a message and call it a success.
        guard (200..<300).contains(answer.status), TrackEditValues.imageExtension(answer.body) != "img" else { return nil }
        return answer.body
    }

    // MARK: Lyrics

    /// Asks once for a song that is about to be heard, also when it has lyrics
    /// that were found automatically: its server may have its own by now.
    func findLyrics(for song: NowPlayingTrack) {
        let track = song.id, isMissing = song.lyrics.isEmpty
        guard !isStopped, findingLyrics[track] == nil, !askedLyrics.contains(track),
              song.lyrics.allSatisfy({ !$0.provenance.userSelected && $0.provenance.origin == "network" }) else { return }
        findingLyrics[track] = Task { [weak self] in
            let isFound = try? await self?.fillLyrics(track)
            self?.findingLyrics[track] = nil
            // Only once the servers have answered; a song that is only here was looked up when it came in.
            guard isMissing, isFound == false, !Task.isCancelled, let self, !self.isStopped, self.askedLyrics.contains(track),
                  (try? await self.session?.read({ try $0.serverItems(of: track).isEmpty })) == false else { return }
            self.onLyricsNotFound?(track)
        }
    }

    /// A few songs a day with lyrics found online.
    func lookAgainForLyrics(on server: String) async {
        for track in (try? await session?.read({ try $0.songsWithFoundLyrics(server: server, limit: 20) })) ?? [] {
            guard !Task.isCancelled, states[server]?.problem == nil else { return }
            _ = try? await fillLyrics(track)
        }
    }

    /// Timed lyrics from a server that has the song. Lyrics without times
    /// are left out: they would only keep better ones away.
    public func fillLyrics(_ track: String) async throws -> Bool {
        guard !isStopped, !askedLyrics.contains(track), let session else { return false }
        for item in try await session.read({ try $0.serverItems(of: track) }) {
            // Not connected yet: asked again another time.
            guard let plugin = sources[SourceInstanceID(item.serverID)]?.plugin else { return false }
            let query = LyricsQuery(trackID: item.itemID, title: "", artist: "")
            do {
                let found = try await plugin.run(.lyrics, on: .track(item.itemID), with: \.lyrics) { try await $0.lyrics(for: query) }
                try Task.checkCancellation()
                guard let found, let text = try? await found.ttml() else { continue }
                let outcome = try await session.write {
                    try await $0.fillLyrics(track, format: .ttml, text: text, source: .network(provider: item.serverID, itemID: item.itemID, at: LibraryStore.nowMs()),
                                            replacingEarlier: true)
                }
                if outcome == .written { return true }
                // As they are here already. Another server's would only take turns with them.
                break
            } catch let error as SourceError {
                if [.unreachable, .signIn].contains(ServerProblem(error)) { return false }
            }
        }
        askedLyrics.insert(track)
        return false
    }

    /// Whether the server has timed lyrics or a cover of its own; `nil`: it
    /// cannot be asked now.
    func has(_ question: DeviceSyncChange.Question, on id: String) async throws -> Bool? {
        guard !isStopped, states[id]?.problem == nil, let source = sources[SourceInstanceID(id)] else { return nil }
        do {
            switch question {
            case .lyrics(let item):
                let query = LyricsQuery(trackID: item, title: "", artist: "")
                return try await source.plugin.run(.lyrics, on: .track(item), with: \.lyrics) { try await $0.lyrics(for: query) }?.isSynced == true
            case .artwork(let artwork):
                return try await Self.cover(artwork, from: source) != nil
            }
        } catch let error as SourceError {
            return switch error {
            case .notFound, .notSupported, .notOffered: false
            default: nil
            }
        }
    }

    // MARK: One recording

    /// Files that came in are compared with the servers' songs once no more
    /// arrive.
    func songsAdded() {
        comparing?.cancel()
        guard !isStopped, !states.isEmpty else { return }
        comparing = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            await self.mergeVersions()
        }
    }

    /// Brings the library in line with the setting.
    public func mergeVersions() async {
        do { try await mergeVersions(of: Array(states.keys)) } catch {
            Log.debug("[Servers] not compared: \(error)", category: .library)
        }
    }

    private func mergeVersions(of servers: [String]) async throws {
        try await session?.write { store in
            guard await AppSettings.shared.serverSongMergesVersions else { return try await store.separateFoundRecordings() }
            for id in servers { try await store.linkIdenticalSongs(of: id) }
            try await store.linkSongsAlike()
        }
    }

    /// Servers misread some files, such as FLAC audio named `.mp3`.
    func songOpened(_ track: UUID, seconds: Double) {
        guard !isStopped, let session, seconds.isFinite, seconds > 0 else { return }
        Task {
            do { try await session.write { try await $0.serverSongMeasured(track.uuidString, milliseconds: Int64((seconds * 1000).rounded())) } } catch {
                Log.debug("[Servers] length not kept: \(error)", category: .library)
            }
        }
    }

    /// All of a song has arrived: a file here with the same content is the
    /// same recording.
    func songArrived(_ song: RemoteTrackID, at file: URL) {
        guard !isStopped, let session, AppSettings.shared.serverSongMergesVersions, compared.insert(song).inserted else { return }
        Task {
            do {
                let server = song.source.rawValue, item = song.item
                guard let same = try await session.read({ try $0.identicalSongs(item, server: server, file: file) }) else { return }
                try await session.write { try await $0.linkRecording(same, evidence: .content) }
            } catch { Log.debug("[Servers] not compared: \(error)", category: .library) }
        }
    }

    private func savePassword(_ password: String, for id: String) async throws {
        let passwords = passwords
        try await offMain { try passwords.save(password, for: id) }
    }

    private func removePassword(_ id: String) async {
        let passwords = passwords
        try? await offMain { passwords.remove(id) }
    }
}

nonisolated extension ServerSong {
    private static let losslessTypes: Set<String> = ["flac", "wav", "aif", "aiff", "ape", "wv", "tta", "dsf", "dff"]

    init(_ song: SourceTrack) {
        let type = song.file.type?.lowercased()
        self.init(
            id: song.id, title: song.title, artists: song.artists.map(\.name), album: song.album?.title,
            albumArtists: song.album?.artists.map(\.name) ?? [], milliseconds: song.milliseconds ?? 0,
            trackNumber: song.trackNumber, discNumber: song.discNumber, year: song.year, genre: song.genre,
            audio: ImportedAudio(
                format: type, bitrateKbps: song.file.kilobitsPerSecond, sampleRate: song.file.sampleRate.map(Double.init),
                bitDepth: song.file.bitDepth, channels: song.file.channels,
                // M4A may be either.
                isLossless: type == "m4a" ? nil : type.map(Self.losslessTypes.contains)),
            bytes: song.file.bytes ?? 0, artworkID: song.artworkID)
    }
}

nonisolated extension SourceLyrics {
    /// `nil` for lyrics without times.
    func ttml() async throws -> String? {
        guard isSynced else { return nil }
        guard lines.contains(where: { !$0.words.isEmpty }) else {
            return try await LyricsTTMLConverter.ttml(from: lrc, options: .init(applyOffsetTag: false))
        }
        func range(_ start: Int64, _ end: Int64?) -> LyricRange { LyricRange(Double(start) / 1000, end.map { Double($0) / 1000 }) }
        func words(_ words: [Word]) -> [LyricWord] { words.map { LyricWord(text: $0.text, range: range($0.start, $0.end)) } }
        return try await LyricsTTMLConverter.ttml(from: LyricsDocument(groups: lines.compactMap { line in
            guard let start = line.start, !line.text.allSatisfy(\.isWhitespace) else { return nil }
            guard !line.words.isEmpty else { return LyricGroup(main: LyricLine(range: range(start, line.end), text: line.text)) }
            return LyricGroup(
                main: LyricLine(range: range(start, line.end), words: words(line.words), isWordTimed: true, isDuet: line.isOtherSinger),
                background: line.background.first.map {
                    LyricLine(range: range($0.start, line.background.last?.end), words: words(line.background), isWordTimed: true, isBackground: true)
                })
        }))
    }

    var lrc: String {
        lines.compactMap { line in
            line.start.map { String(format: "[%02d:%02d.%03d]", Int($0 / 60_000), Int($0 / 1000 % 60), Int($0 % 1000)) + line.text }
        }.joined(separator: "\n")
    }
}
