//
//  StoreDeviceSyncService.swift
//  kmgccc_player
//
//  Muci Sync for the music servers of a library: connects, and runs a round
//  (DeviceSyncRound) after a change here and every few minutes.
//

import AppKit
import CryptoKit
import Foundation
import MuciBackgroundWork
import MuciFoundation
import MuciLibraryStore
import MuciSync
import Observation

@MainActor
@Observable
public final class StoreDeviceSyncService {
    public struct State: Equatable {
        public var address: URL
        /// What the service calls itself.
        public var name: String?
        /// The listener let it begin. Until then nothing is exchanged.
        public var hasBegun = false
        public var isSyncing = false
        /// Of the round under way.
        public var received = 0
        public var sent = 0
        /// Lyrics, covers and the like that wait for a quiet moment.
        public var filesLeft = 0
        var problem: DeviceSyncProblem?
        public var syncedAt: Date?

        /// Why it does not sync, for the listener.
        public var message: String? { problem?.explanation }
        /// This device has to sign in again.
        public var needsConnection: Bool { problem == .signedOut }
    }

    private nonisolated static let interval: Duration = .seconds(5 * 60)
    /// An edit is rarely the only one.
    private nonisolated static let changeDelay: Duration = .seconds(2)

    /// By the server's ID. Without an entry it has no Muci Sync.
    public private(set) var states: [String: State] = [:]
    @ObservationIgnored private weak var session: StoreLibrarySession?
    @ObservationIgnored private weak var servers: StoreServerService?
    @ObservationIgnored private let passwords: ServerPasswords
    /// What this device was given by each Muci Sync, by the sync's ID.
    @ObservationIgnored private let tokens: ServerPasswords
    @ObservationIgnored private var running: [String: Task<Void, Never>] = [:]
    /// How urgent the next round is, by the server's ID.
    @ObservationIgnored private var wanted: [String: BackgroundWorkPriority] = [:]
    @ObservationIgnored private let owner: BackgroundWorkOwner
    @ObservationIgnored private weak var scheduler: BackgroundWorkScheduler?
    /// Where each was reached last, by the server's ID.
    @ObservationIgnored private var reached: [String: URL] = [:]
    @ObservationIgnored private var following: [Task<Void, Never>] = []
    @ObservationIgnored private var isStopped = false
    @ObservationIgnored private var appObserver: (any NSObjectProtocol)?
    /// Back at the Mac, news are fetched if the last ones are this old.
    private static let returnInterval: TimeInterval = 60
    /// A round nobody waits for sends no more than this; the rest goes when
    /// the Mac is idle, or bit by bit.
    private static let filesAtOnce = 20
    private static let day: Int64 = 24 * 3600 * 1000

    init(session: StoreLibrarySession, servers: StoreServerService, owner: BackgroundWorkOwner, scheduler: BackgroundWorkScheduler,
         passwords: ServerPasswords = ServerPasswords(),
         tokens: ServerPasswords = ServerPasswords(service: "\(Bundle.main.bundleIdentifier ?? "kmgccc.player").device-sync")) {
        self.session = session
        self.servers = servers
        self.owner = owner
        self.scheduler = scheduler
        self.passwords = passwords
        self.tokens = tokens
    }

    func start() async {
        for sync in await known() {
            states[sync.serverID] = State(address: sync.url, name: await place(of: sync)?.name, hasBegun: sync.startedAt != nil, syncedAt: sync.syncedAt.map { Date(timeIntervalSince1970: Double($0) / 1000) })
            request(sync.serverID, .upcoming)
        }
        followChanges()
        guard !isStopped else { return }
        appObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                for (server, state) in self.states where state.syncedAt.map({ -$0.timeIntervalSinceNow > Self.returnInterval }) ?? true { self.request(server, .upcoming) }
            }
        }
    }

    func stop() async {
        isStopped = true
        wanted = [:]
        if let appObserver { NotificationCenter.default.removeObserver(appObserver) }
        appObserver = nil
        let tasks = following + Array(running.values)
        tasks.forEach { $0.cancel() }
        for task in tasks { await task.value }
    }

    private func known() async -> [DeviceSync] {
        (try? await session?.read { try $0.deviceSyncs().filter { $0.kind == MuciSyncService.kind } }) ?? []
    }

    private func followChanges() {
        guard !isStopped, let store = session?.store else { return }
        let subscription = store.changes.subscribe()
        following.append(Task { [weak self] in
            var sending: Task<Void, Never>?
            await withTaskCancellationHandler {
                while await subscription.next() != nil {
                    guard self?.states.isEmpty == false else { continue }
                    sending?.cancel()
                    sending = Task {
                        try? await Task.sleep(for: Self.changeDelay)
                        if !Task.isCancelled { await self?.sendChanges() }
                    }
                }
            } onCancel: { subscription.cancel() }
            sending?.cancel()
        })
        following.append(Task { [weak self] in
            while (try? await Task.sleep(for: Self.interval)) != nil {
                guard let self else { return }
                self.states.keys.forEach { self.request($0, .upcoming) }
            }
        })
    }

    private func sendChanges() async {
        for sync in await known() where (try? await session?.read { try $0.hasDeviceSyncChanges(sync.id) }) == true { request(sync.serverID, .upcoming) }
    }

    /// A music server answers again, and so may what runs beside it.
    func wake() {
        for (server, state) in states where [.unreachable, .offline, .serverUnreachable].contains(state.problem) { request(server, .upcoming) }
    }

    // MARK: Connecting

    /// Muci Sync on the host of the music server, where most have it.
    public func find(for server: ServerRecord) async -> URL? {
        for address in server.routes.flatMap(Self.addresses(beside:)) {
            guard !Task.isCancelled else { return nil }
            if (try? await MuciSyncService.info(address, timeout: 3)) != nil { return address }
        }
        return nil
    }

    /// Where a proxy has it that serves the music server by HTTPS too.
    private static let path = "/muci-sync"

    /// Where it may be, given an address of the music server: behind the same
    /// proxy, or at its own port.
    static func addresses(beside route: URL) -> [URL] {
        guard let host = route.host() else { return [] }
        func address(_ scheme: String, _ port: Int?, _ path: String = "") -> URL? {
            var parts = URLComponents()
            (parts.scheme, parts.host, parts.port, parts.path) = (scheme, host, port, path)
            return parts.url
        }
        let plain = address("http", MuciSyncService.port)
        guard route.scheme?.lowercased() == "https" else { return [plain].compactMap(\.self) }
        return [address("https", route.port, path), address("https", MuciSyncService.port), plain].compactMap(\.self)
    }

    /// `nil`: no address can be made of it. A host alone is enough.
    public static func address(from text: String) -> URL? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var parts = URLComponents(string: text.contains("://") ? text : "http://" + text),
              ["http", "https"].contains(parts.scheme?.lowercased()), parts.host?.isEmpty == false else { return nil }
        if parts.port == nil, parts.scheme?.lowercased() == "http" { parts.port = MuciSyncService.port }
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        return parts.url
    }

    /// Connects this device, or connects it again. Both sides keep what they
    /// have; the library is backed up before they meet for the first time.
    public func connect(_ server: ServerRecord, to address: URL) async throws {
        guard let session, !isStopped else { throw StoreLibrarySessionError.closed }
        var address = address
        var info = try await MuciSyncService.info(address)
        if info == nil, address.scheme == "https", address.path().isEmpty {
            // The address of the music server itself.
            address.append(path: Self.path)
            info = try await MuciSyncService.info(address)
        }
        guard let info else { throw DeviceSyncProblem.otherService }
        let passwords = passwords, tokens = tokens, id = server.id
        let password: String
        do { password = try await offMain { try passwords.read(id) } } catch { throw DeviceSyncProblem.wrongSignIn }
        let salt = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let proof = Insecure.MD5.hash(data: Data((password + salt).utf8)).map { String(format: "%02x", $0) }.joined()
        let earlier = await known().first { $0.serverID == id }
        let name = (try? await offMain { Host.current().localizedName }) ?? "Mac"
        let connection = try await MuciSyncService.connect(address, signIn: .init(username: server.account, token: proof, salt: salt),
                                                           deviceName: name, deviceID: earlier?.deviceID)
        try Task.checkCancellation()
        running[id]?.cancel()
        await running[id]?.value
        var sync = earlier ?? DeviceSync(kind: MuciSyncService.kind, serverID: id, url: address, deviceID: connection.deviceID, epoch: connection.epoch)
        sync.url = address
        sync.deviceID = connection.deviceID
        if earlier == nil { _ = try await session.read { try $0.createBackup() } }
        try await offMain { [sync] in try tokens.save(connection.token, for: sync.id) }
        try await session.write { [sync] in try await $0.saveDeviceSync(sync) }
        reached[id] = nil
        states[id] = State(address: address, name: info.name, hasBegun: sync.startedAt != nil, syncedAt: states[id]?.syncedAt)
        await keepPlace(of: sync, info)
        syncNow(id)
    }

    /// What the first round would move.
    public func outlook(_ server: String) async throws -> DeviceSyncOutlook {
        try await reach(server) { [servers] store, sync, service in
            try await DeviceSyncRound(sync.id, in: store, with: service) { [weak servers] in try await servers?.has($0, on: server) }.outlook()
        }
    }

    public func begin(_ server: String) async throws {
        guard let session, let sync = await known().first(where: { $0.serverID == server }) else { throw StoreLibrarySessionError.closed }
        try await session.write { try await $0.beginDeviceSync(sync.id) }
        states[server]?.hasBegun = true
        syncNow(server)
    }

    // MARK: Devices

    /// All devices of the account, this one first.
    public func devices(_ server: String) async throws -> [MuciSyncService.Device] {
        try await reach(server) { _, _, service in try await service.devices() }
            .sorted { $0.isThis != $1.isThis ? $0.isThis : ($0.seenAt ?? 0) > ($1.seenAt ?? 0) }
    }

    /// It has to sign in again; what it has stays there.
    public func remove(_ device: MuciSyncService.Device, from server: String) async throws {
        try await reach(server) { _, _, service in try await service.disconnect(device.id) }
    }

    public static func message(for error: any Error) -> String { (error as? DeviceSyncProblem)?.explanation ?? "未能完成，请再试一次" }

    /// What was synced stays, here and there.
    public func disconnect(_ server: String) async throws {
        guard let session else { throw StoreLibrarySessionError.closed }
        running[server]?.cancel()
        await running[server]?.value
        guard let sync = await known().first(where: { $0.serverID == server }) else { return }
        let tokens = tokens
        if let token = try? await offMain({ try tokens.read(sync.id) }) {
            let service = MuciSyncService(address: sync.url, token: token)
            // Out of reach, it keeps the device on its list until it is taken off there.
            try? await service.disconnect(sync.deviceID)
            service.close()
        }
        try await session.write {
            try await $0.removeDeviceSync(sync.id)
            _ = try await $0.setSetting(Place.key(sync), nil)
        }
        reached[server] = nil
        try? await offMain { tokens.remove(sync.id) }
        states[server] = nil
    }

    // MARK: Syncing

    /// The listener waits for it: at once, and all of it.
    public func syncNow(_ server: String) { request(server, .userRequested) }

    /// One round at a time, when the scheduler has room for it.
    private func request(_ server: String, _ priority: BackgroundWorkPriority) {
        guard !isStopped, states[server]?.hasBegun == true else { return }
        wanted[server] = min(wanted[server] ?? priority, priority)
        if running[server] == nil { submit(server) } else { scheduler?.promote(taskKey: taskKey(server), to: priority) }
    }

    private func taskKey(_ server: String) -> String { "\(BackgroundWorkDomain.deviceSync.rawValue)|\(owner)|\(server)" }

    private func submit(_ server: String) {
        guard let scheduler, let priority = wanted[server] else { return }
        let handle = scheduler.submit(key: taskKey(server), owner: owner, domain: .deviceSync, priority: priority, resources: .network) { [weak self] context in
            await self?.run(server, context) ?? .cancelled
        }
        running[server] = Task { [weak self] in
            let outcome = await withTaskCancellationHandler { await handle.value() } onCancel: { Task { @MainActor in handle.cancel() } }
            guard let self else { return }
            self.running[server] = nil
            // Asked for meanwhile. After a failure the next occasion will do.
            if outcome == .completed, !self.isStopped { self.submit(server) } else { self.wanted[server] = nil }
        }
    }

    private func run(_ server: String, _ context: BackgroundWorkContext) async -> BackgroundWorkOutcome {
        let priority = wanted.removeValue(forKey: server) ?? .upcoming
        states[server]?.isSyncing = true
        states[server]?.received = 0
        states[server]?.sent = 0
        defer { states[server]?.isSyncing = false }
        do {
            let left = try await round(server, context, fileLimit: priority == .upcoming ? Self.filesAtOnce : .max)
            states[server]?.syncedAt = .now
            states[server]?.filesLeft = left
            states[server]?.problem = nil
            if left > 0 { request(server, .idleBatch) }
            return .completed
        } catch is CancellationError {
            return .cancelled
        } catch {
            guard !Task.isCancelled else { return .cancelled }
            states[server]?.problem = LibraryStoreError.isOutOfSpace(error) ? .noSpaceHere : error as? DeviceSyncProblem ?? .failed(String(describing: error))
            Log.warning("[DeviceSync] not synced: \(error)", category: .library)
            return .failed(String(describing: error))
        }
    }

    /// Returns how many files are left for another round.
    private func round(_ server: String, _ context: BackgroundWorkContext, fileLimit: Int) async throws -> Int {
        var looksAgain = false
        let report = try await reach(server) { [servers] store, sync, service in
            looksAgain = sync.comparedAt.map { LibraryStore.nowMs() - $0 > Self.day } ?? false
            return try await DeviceSyncRound(sync.id, in: store, with: service, progress: { report in
                Task { @MainActor [weak self] in
                    guard self?.states[server]?.isSyncing == true else { return }
                    self?.states[server]?.received = report.received
                    self?.states[server]?.sent = report.sent
                }
            }, fileLimit: fileLimit, pause: { try await context.checkpoint() }) { [weak servers] in try await servers?.has($0, on: server) }.run()
        }
        if !report.isEmpty {
            Log.info("[DeviceSync] received \(report.received), sent \(report.sent), on the server \(report.unneeded)\(report.isIncomplete ? ", to be continued" : "")", category: .library)
        }
        if looksAgain { await servers?.lookAgainForLyrics(on: server) }
        // Its addresses may be others by now.
        guard let sync = await known().first(where: { $0.serverID == server }) else { return report.filesLeft }
        if !looksAgain, await place(of: sync) != nil { return report.filesLeft }
        if let info = try? await MuciSyncService.info(reached[server] ?? sync.url) { await keepPlace(of: sync, info) }
        return report.filesLeft
    }

    /// Runs `body` with the service at the first address that answers.
    private func reach<Value: Sendable>(_ server: String, _ body: (LibraryStore, DeviceSync, MuciSyncService) async throws -> Value) async throws -> Value {
        guard let store = session?.store, !isStopped, let sync = await known().first(where: { $0.serverID == server }) else { throw CancellationError() }
        let tokens = tokens, token: String
        do { token = try await offMain { try tokens.read(sync.id) } } catch { throw DeviceSyncProblem.signedOut }
        var problem = DeviceSyncProblem.unreachable
        let place = await place(of: sync)
        var ways = await addresses(of: sync)
        // Connected by HTTPS, the token is never sent without it.
        if sync.url.scheme != "https" {
            for other in place?.addresses ?? [] where !ways.contains(other) { ways.append(other) }
        }
        // The one that answered last answers first.
        if let last = reached[server], let index = ways.firstIndex(of: last) { ways.insert(ways.remove(at: index), at: 0) }
        for address in ways {
            try Task.checkCancellation()
            do {
                // Elsewhere something else may have this port: the token is only for Muci Sync.
                if address != sync.url {
                    guard let info = try await MuciSyncService.info(address, timeout: 3), place?.id == nil || info.id == place?.id else { continue }
                }
                let service = MuciSyncService(address: address, token: token)
                defer { service.close() }
                let value = try await body(store, sync, service)
                reached[server] = address
                return value
            } catch let error as DeviceSyncProblem where [.unreachable, .offline].contains(error) { problem = error }
        }
        throw problem
    }

    /// Which service it is, and by what other addresses it can be reached.
    private nonisolated struct Place: Codable {
        var id, name: String?
        var addresses: [URL]

        static func key(_ sync: DeviceSync) -> String { "device_sync.place.\(sync.id)" }
    }

    private func place(of sync: DeviceSync) async -> Place? {
        guard case .text(let text)? = try? await session?.read({ try $0.setting(Place.key(sync)) }) else { return nil }
        return try? JSONDecoder().decode(Place.self, from: Data(text.utf8))
    }

    /// Without it the service is still reached where it was connected.
    private func keepPlace(of sync: DeviceSync, _ info: MuciSyncService.Info) async {
        let tokens = tokens
        guard info.id != nil, let session, let token = try? await offMain({ try tokens.read(sync.id) }) else { return }
        let service = MuciSyncService(address: reached[sync.serverID] ?? sync.url, token: token)
        defer { service.close() }
        guard let addresses = try? await service.addresses(),
              let data = try? JSONEncoder().encode(Place(id: info.id, name: info.name, addresses: addresses)) else { return }
        _ = try? await session.write { try await $0.setSetting(Place.key(sync), .text(String(decoding: data, as: UTF8.self))) }
        states[sync.serverID]?.name = info.name
    }

    /// On another network the host goes by another address, as the music
    /// server beside it does.
    private func addresses(of sync: DeviceSync) async -> [URL] {
        let routes = (try? await session?.read { try $0.servers().first { $0.id == sync.serverID }?.routes }) ?? []
        guard let host = sync.url.host(), routes.contains(where: { $0.host() == host }) else { return [sync.url] }
        return [sync.url] + routes.compactMap { route in
            guard let other = route.host(), other != host, var parts = URLComponents(url: sync.url, resolvingAgainstBaseURL: false) else { return nil }
            if sync.url.path() == Self.path {
                guard route.scheme == "https" else { return nil }
                parts.port = route.port
            }
            parts.host = other
            return parts.url
        }
    }
}

private nonisolated extension DeviceSyncProblem {
    var explanation: String {
        switch self {
        case .unreachable: "暂时无法连接 Muci Sync，恢复后会继续同步"
        case .offline: "这台 Mac 没有连接网络，恢复后会继续同步"
        case .otherService: "这个地址没有找到 Muci Sync，请检查地址，并确认它正在运行"
        case .needsSecureAddress: "公网地址需要使用 https"
        case .wrongSignIn: "Navidrome 没有接受这个账号，请先检查音乐服务器的密码"
        case .tooManyAttempts: "登录失败次数过多，请过几分钟再试"
        case .serverUnreachable: "Muci Sync 连不上 Navidrome，请检查它的设置"
        case .signedOut: "这台设备的登录已失效，请重新连接"
        case .noSpace: "Muci Sync 所在设备的磁盘已满，清理后会继续同步"
        case .noSpaceHere: "这台 Mac 的磁盘已满，清理后会继续同步"
        case .resync, .tooLarge, .notFound, .failed: "未能完成同步，稍后会再试"
        }
    }
}
