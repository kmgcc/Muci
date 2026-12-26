//
//  StoreServerService.swift
//  kmgccc_player
//
//  The music servers of a library: signs in, picks the address that answers
//  and brings the list of songs into the library.
//

import Foundation
import MuciLibraryStore
import MusicSources
import Observation
import PluginKit

/// Why a server cannot be used now.
nonisolated enum ServerProblem: Error, LocalizedError, Equatable {
    case unreachable, signIn, address, needsSecureAddress, incompleteAddress, otherAddress, notPermitted, otherServer, pluginOff, failed

    var errorDescription: String? {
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

    init(_ error: any Error) {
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
final class StoreServerService {
    struct State: Equatable {
        var isConnecting = false
        /// Songs read so far while the list is on its way.
        var songsRead: Int?
        var problem: ServerProblem?
        var report: ServerReport?
        var isBusy: Bool { isConnecting || songsRead != nil }
    }

    /// The list is read again when a library opens, after this long.
    nonisolated static let refreshInterval: Duration = .seconds(6 * 3600)
    private static let pageTimeout: Duration = .seconds(60)

    private(set) var states: [String: State] = [:]
    @ObservationIgnored private weak var session: StoreLibrarySession?
    @ObservationIgnored private let sources: RemoteSourceRegistry
    @ObservationIgnored private let passwords: ServerPasswords
    @ObservationIgnored private let plugins: MusicPlugins
    @ObservationIgnored private var running: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var networkObserver: UUID?
    @ObservationIgnored private var isStopped = false

    init(session: StoreLibrarySession, sources: RemoteSourceRegistry, passwords: ServerPasswords = ServerPasswords(),
         plugins: MusicPlugins = .shared) {
        self.session = session
        self.sources = sources
        self.passwords = passwords
        self.plugins = plugins
    }

    func start() async {
        guard let servers = try? await session?.read({ try $0.serverOverviews().value }), !isStopped else { return }
        for item in servers {
            let age = item.indexedAt.map { Date.now.timeIntervalSince1970 - Double($0) / 1000 } ?? .infinity
            connect(item.server, readsSongs: age > Double(Self.refreshInterval.components.seconds))
        }
        networkObserver = SystemConditionMonitor.shared.addObserver { [weak self] event in
            guard case .network = event, SystemConditionMonitor.shared.network.isAvailable else { return }
            self?.networkChanged()
        }
    }

    func stop() async {
        isStopped = true
        if let networkObserver { SystemConditionMonitor.shared.removeObserver(networkObserver) }
        networkObserver = nil
        let tasks = Array(running.values)
        tasks.forEach { $0.cancel() }
        for task in tasks { await task.value }
    }

    /// Another network may lead to the server over another address, or again.
    private func networkChanged() {
        for id in states.keys where running[id] == nil {
            refresh(id, readsSongs: states[id]?.problem == .unreachable)
        }
    }

    // MARK: Adding and changing

    /// Signs in without keeping anything, before a library is there to add to.
    static func verify(_ server: ServerRecord, password: String, plugins: MusicPlugins = .shared) async throws -> PendingServer {
        guard let plugin = plugins.enabled(server.pluginID) else { throw ServerProblem.pluginOff }
        let report = try await check(connection(server), plugin: plugin, password: password)
        var server = server
        if server.displayName.isEmpty { server.displayName = report?.name ?? plugin.descriptor.name }
        return PendingServer(record: server, password: password)
    }

    func verify(_ server: ServerRecord, password: String) async throws -> PendingServer {
        try await Self.verify(server, password: password, plugins: plugins)
    }

    /// Adds a server that `verify` found in order.
    func add(_ pending: PendingServer) async throws {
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
    func change(_ server: ServerRecord, password: String?) async throws {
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
    func pluginChanged(_ pluginID: String) async {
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

    func remove(_ id: String) async throws {
        guard let session else { throw StoreLibrarySessionError.closed }
        await cancel(id)
        try await session.write { try await $0.removeServer(id) }
        sources.disconnect(SourceInstanceID(id))
        states[id] = nil
        await removePassword(id)
        await session.leaveEmptyPages()
    }

    /// What can be done with this server, and why not.
    func status(of operation: PluginOperation, on id: String) -> OperationStatus? {
        sources[SourceInstanceID(id)]?.plugin.status(of: operation)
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

    /// Connects again and, if asked to, reads the list of songs.
    func refresh(_ id: String, readsSongs: Bool) {
        guard !isStopped, running[id] == nil, let source = sources[SourceInstanceID(id)] else { return }
        states[id, default: State()].isConnecting = true
        states[id]?.problem = nil
        running[id] = Task { [weak self] in
            do {
                let report = try await Self.connect(source)
                self?.states[id]?.report = report
                self?.states[id]?.isConnecting = false
                if readsSongs { try await self?.readSongs(of: id, from: source.plugin) }
            } catch is CancellationError {
            } catch {
                Log.warning("[Servers] refresh failed: \(error)", category: .library)
                self?.states[id]?.problem = ServerProblem(error)
            }
            self?.states[id]?.isConnecting = false
            self?.states[id]?.songsRead = nil
            self?.running[id] = nil
        }
    }

    private func cancel(_ id: String) async {
        guard let task = running[id] else { return }
        task.cancel()
        await task.value
    }

    private func readSongs(of id: String, from plugin: PluginInstance) async throws {
        states[id]?.songsRead = 0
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
            states[id]?.songsRead = listed.count
            next = page.next
        }
        let all = listed
        try await session?.write { try await $0.finishServerCatalog(id, listed: all) }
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
            bytes: song.file.bytes ?? 0)
    }
}
