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
    case unreachable, signIn, address, notPermitted, otherServer, failed

    var errorDescription: String? {
        switch self {
        case .unreachable: "暂时无法连接服务器"
        case .signIn: "账号或密码不正确"
        case .address: "请检查服务器地址。公网地址需要使用 https"
        case .notPermitted: "当前账号没有权限读取曲库"
        case .otherServer: "这个地址的歌曲与之前的不同，请确认是同一台服务器"
        case .failed: "未能读取服务器的内容"
        }
    }

    init(_ error: any Error) {
        self = switch error {
        case let error as ServerProblem: error
        case SourceError.timedOut, SourceError.unreachable: .unreachable
        case SourceError.signIn: .signIn
        case SourceError.setup, SourceError.hostNotAllowed: .address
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
    @ObservationIgnored private var running: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var networkObserver: UUID?
    @ObservationIgnored private var isStopped = false

    init(session: StoreLibrarySession, sources: RemoteSourceRegistry, passwords: ServerPasswords = ServerPasswords()) {
        self.session = session
        self.sources = sources
        self.passwords = passwords
    }

    func start() async {
        guard let servers = try? await session?.read({ try $0.serverOverviews().value }), !isStopped else { return }
        for item in servers {
            do { try register(item.server) } catch {
                Log.error("[Servers] not connected: \(error)", category: .library)
                continue
            }
            let age = item.indexedAt.map { Date.now.timeIntervalSince1970 - Double($0) / 1000 } ?? .infinity
            refresh(item.id, readsSongs: age > Double(Self.refreshInterval.components.seconds))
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

    /// Signs in first: nothing is kept of a server that does not answer.
    func add(name: String, account: String, password: String, routes: [URL]) async throws {
        let id = SourceInstanceID.new()
        let connection = SourceConnection(id: id, pluginID: OpenSubsonicPlugin().descriptor.id, account: account, routes: routes)
        let report = try await Self.check(connection, password: password)
        let server = ServerRecord(id: id.rawValue, pluginID: connection.pluginID, displayName: name.isEmpty ? report?.name ?? "" : name,
                                  account: account, routes: routes)
        guard let session, !isStopped else { throw StoreLibrarySessionError.closed }
        try await savePassword(password, for: server.id)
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
        let current = if let password { password } else { try await offMain { try passwords.read(id) } }
        _ = try await Self.check(Self.connection(server), password: current)
        guard let session, !isStopped else { throw StoreLibrarySessionError.closed }
        await cancel(id)
        if let password { try await savePassword(password, for: id) }
        try await session.write { try await $0.saveServer(server) }
        try register(server)
        refresh(id, readsSongs: true)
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

    private func register(_ server: ServerRecord) throws {
        guard let plugin = BuiltInPlugins.plugin(server.pluginID) else { throw ServerProblem.failed }
        let passwords = passwords, id = server.id
        try sources.connect(Self.connection(server), plugin: plugin) { try await offMain { try passwords.read(id) } }
        states[id] = State()
    }

    private nonisolated static func check(_ connection: SourceConnection, password: String) async throws -> ServerReport? {
        guard let plugin = BuiltInPlugins.plugin(connection.pluginID) else { throw ServerProblem.failed }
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
                guard found == .unreachable || found == .address else { throw found }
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
