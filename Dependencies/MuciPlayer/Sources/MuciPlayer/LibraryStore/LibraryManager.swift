//
//  LibraryManager.swift
//  kmgccc_player
//
//  The libraries this Mac knows and the one that is open (design §16).
//  Every operation waits for the one before it and, once begun, finishes
//  even if whoever asked for it is gone (§11.4).
//

import AppKit
import Foundation
import MuciFoundation
import MuciLibraryStore
import MuciModels
import Observation

public nonisolated enum LibraryManagerError: LocalizedError, Equatable {
    case noLibrary
    /// In the old JSON format, or begun to be upgraded and not finished.
    case needsMigration(URL)
    case unreadable
    /// The database file is broken; a backup brings the library back.
    case damaged(URL)
    case newerFormat
    /// An older library is backed up before it is upgraded.
    case noSpaceToUpgrade
    /// Registered, but gone from where it was.
    case missing(String)
    case notRegistered
    /// Reconnecting found another library.
    case otherLibrary
    case inUse
    case network, cloudSync
    case emptyName
    case occupied(String)
    /// A Finder copy of a registered library: open it as a new one, or the
    /// original.
    case copy(at: URL, original: URL)
    case registryUnreadable
    case registryNotSaved
    case notCreated
    case notMoved
    case notRecycled(String)
    /// An old library with a music folder inside it.
    case holdsMusic

    public var errorDescription: String? {
        switch self {
        case .noLibrary: "所选位置没有资料库。"
        case .needsMigration: "这是旧版资料库，升级后即可打开。"
        case .unreadable: "资料库文件无法读取或格式不兼容。"
        case .damaged: "资料库文件已损坏，需要从备份恢复。"
        case .newerFormat: "资料库由较新版本的 Muci 写入，请更新后打开。"
        case .noSpaceToUpgrade: "磁盘空间不足，无法备份并升级资料库。请清理空间后重试。"
        case .missing: "找不到资料库，请重新选择位置。"
        case .notRegistered: "资料库列表已变化，请重新选择。"
        case .otherLibrary: "所选位置属于另一资料库。"
        case .inUse: "资料库正在被另一个 Muci 使用。"
        case .network: "资料库需要存放在本机或直接连接的磁盘，网络磁盘可作为音乐来源。"
        case .cloudSync: "云端同步文件夹会损坏资料库，请选择其他位置。"
        case .emptyName: "资料库名称不能为空。"
        case .occupied(let path): "该位置已有其他内容：\(path)。请选择另一个存储目录，或清理后重试。"
        case .copy(_, let original): "这是资料库的副本，原资料库位于 \(original.path)。"
        case .registryUnreadable: "资料库列表无法读取。"
        case .registryNotSaved: "无法保存资料库列表，请检查磁盘空间和访问权限。"
        case .notCreated: "创建资料库失败，请检查存储目录权限后重试。"
        case .notMoved: "资料库没有移动，请检查目标位置的空间和权限。"
        case .notRecycled(let reason): "资料库没有移到废纸篓：\(reason)"
        case .holdsMusic: "旧资料库中有正在使用的音乐文件夹，请先将它移到别处。"
        }
    }

    /// What the user reads for anything that kept a library from opening.
    static func of(_ error: any Error, at root: URL? = nil) -> any Error {
        switch error {
        case LibraryLeaseError.inUse: LibraryManagerError.inUse
        case LibraryStoreError.newerSchema: LibraryManagerError.newerFormat
        case _ where LibraryStoreError.isOutOfSpace(error): LibraryManagerError.noSpaceToUpgrade
        case _ where LibraryStoreError.isDamage(error): root.map(LibraryManagerError.damaged) ?? .unreadable
        case is LibraryStoreError, is LibraryLeaseError: LibraryManagerError.unreadable
        case LibraryOpenError.noLibrary: LibraryManagerError.noLibrary
        case LibraryOpenError.migrationNotFinished: LibraryManagerError.needsMigration(root ?? URL(fileURLWithPath: "/"))
        case StoreLibrarySessionError.copyNeedsDecision(let original):
            LibraryManagerError.copy(at: root ?? URL(fileURLWithPath: "/"), original: URL(fileURLWithPath: original, isDirectory: true))
        case is LibraryManagerError, is StoreLibrarySessionError, is CancellationError: error
        default: LibraryManagerError.unreadable
        }
    }

    public static func message(for error: any Error) -> String {
        (of(error) as? LocalizedError)?.errorDescription ?? "无法打开资料库，请重试。"
    }
}

extension LibraryRegistryV2.Entry {
    public nonisolated var rootURL: URL { URL(fileURLWithPath: path, isDirectory: true) }
    public nonisolated var libraryMode: MusicLibraryMode? { mode.flatMap(MusicLibraryMode.init(rawValue:)) }
    public nonisolated var uuid: UUID? { UUID(uuidString: id) }
}

@MainActor
@Observable
public final class LibraryManager {
    public typealias Entry = LibraryRegistryV2.Entry

    public enum Launch {
        case opened
        /// Nothing anywhere: the first library is to be made.
        case noLibrary
        /// Only libraries in the old JSON format.
        case needsMigration
        case failed(any Error)
    }

    public enum Creation {
        case created(StoreLibrarySession)
        /// The chosen folder is a library.
        case existing(LibraryInfo, root: URL)
    }

    public struct Relocation {
        public let root: URL
        /// Copied to another volume; the old folder is still there.
        public let leftCopy: Bool
    }

    public private(set) var registry = LibraryRegistryV2()
    public private(set) var session: StoreLibrarySession?
    /// One library is closing or another one is being put together.
    public private(set) var isTransitioning = false
    /// The library last found damaged, until it is open again.
    public private(set) var damaged: DamagedLibrary?
    /// Libraries in the old JSON format found on this Mac, the one last used first.
    public internal(set) var legacyLibraries: [LegacyLibrary] = []
    /// Operations running or waiting.
    private(set) var pendingOperations = 0

    /// The open library's services have stopped; the window lets go of it.
    @ObservationIgnored public var willClose: (@MainActor () async -> Void)?
    @ObservationIgnored public var didOpen: (@MainActor (StoreLibrarySession) async -> Void)?
    /// The open library settled how it keeps local songs.
    @ObservationIgnored public var didChooseMode: (@MainActor () -> Void)?
    /// Offers the upgrade of the old library at a folder someone opened;
    /// false when this is not the time.
    @ObservationIgnored public var offerUpgrade: (@MainActor (URL) -> Bool)?
    /// The library stays usable, but something about it could not be kept.
    @ObservationIgnored public var onProblem: (@MainActor (LibraryManagerError) -> Void)?

    @ObservationIgnored let registryURL: URL
    @ObservationIgnored let legacyRegistryURL: URL
    @ObservationIgnored let defaultRoots: [URL]
    /// The user's choices for other apps' songs, the same in every library.
    @ObservationIgnored let choices: ExternalPlaybackChoices
    @ObservationIgnored let recycle: @Sendable (URL) async throws -> Void
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var last: Task<Void, Never>?

    /// `defaultRoots`: where a library is looked for when none is listed;
    /// the last one is where the first is made.
    public init(registryURL: URL = LibraryManager.defaultRegistryURL, legacyRegistryURL: URL = LegacyLibraryList.defaultURL,
         defaultRoots: [URL] = LibraryLocationStore.factoryDefaultRootURLs, choices: ExternalPlaybackChoices = ExternalPlaybackChoices(),
         recycle: @escaping @Sendable (URL) async throws -> Void = LibraryManager.moveToTrash) {
        self.registryURL = registryURL
        self.legacyRegistryURL = legacyRegistryURL
        self.defaultRoots = defaultRoots
        self.choices = choices
        self.recycle = recycle
    }

    /// `LibraryRegistry-v2.json` beside the v1 list, which stays as it is so
    /// an older build still opens its libraries.
    public nonisolated static var defaultRegistryURL: URL {
        LegacyLibraryList.defaultURL.deletingLastPathComponent().appendingPathComponent("LibraryRegistry-v2.json")
    }

    public nonisolated static func moveToTrash(_ url: URL) async throws {
        _ = try await NSWorkspace.shared.recycle([url])
    }

    public var libraries: [Entry] { registry.entries }
    public var isBusy: Bool { pendingOperations > 0 }
    public func library(_ id: UUID) -> Entry? { registry.entries.first { $0.uuid == id } }

    public static func message(for library: DamagedLibrary) -> String {
        guard let backup = library.backup else { return "资料库文件已损坏，也没有可用的备份。" }
        return "资料库文件已损坏，可以恢复到 \(backup.createdAt.formatted(date: .long, time: .shortened)) 的备份。损坏的文件会留在资料库文件夹里。"
    }

    public struct DamagedLibrary: Equatable {
        public let id: UUID?
        public let root: URL
        /// The newest one that can be read.
        public let backup: LibraryStore.BackupFile?

        public nonisolated init(id: UUID?, root: URL, backup: LibraryStore.BackupFile?) {
            self.id = id
            self.root = root
            self.backup = backup
        }
    }

    // MARK: Launch

    public func openAtLaunch() async -> Launch {
        await exclusively { [self] in
            do {
                try await loadRegistry()
            } catch {
                Log.error("[LibraryManager] list not readable: \(error)", category: .library)
                return .failed(LibraryManagerError.registryUnreadable)
            }
            _ = await followMoves()
            if let active = registry.activeLibraryID.flatMap({ registry.entry($0) }) {
                do {
                    try await performOpen(active)
                    return .opened
                } catch {
                    Log.error("[LibraryManager] active library not opened \(active.id): \(error)", category: .library)
                    return .failed(error)
                }
            }
            return await openAny()
        }
    }

    /// After a launch without a library: the active one again, then any
    /// other, then the first one is made.
    public func retry() async -> Launch {
        await exclusively { [self] in
            if session != nil { return .opened }
            do { try await loadRegistry() } catch { return .failed(LibraryManagerError.registryUnreadable) }
            _ = await followMoves()
            let outcome = await openAny()
            guard case .noLibrary = outcome else { return outcome }
            return await makeDefault()
        }
    }

    /// The library an App that was never set up works with.
    public func createDefault() async -> Launch {
        await exclusively { [self] in session != nil ? .opened : await makeDefault() }
    }

    // MARK: Opening

    @discardableResult
    public func open(_ id: UUID) async throws -> StoreLibrarySession {
        try await exclusively { [self] in
            guard let entry = library(id) else { throw LibraryManagerError.notRegistered }
            return try await performOpen(entry)
        }
    }

    /// A library folder, or a folder with one of the usual names in it.
    @discardableResult
    public func open(at url: URL) async throws -> StoreLibrarySession {
        try await exclusively { [self] in try await performOpen(at: url, expecting: nil) }
    }

    /// A listed library that was moved while nobody looked.
    @discardableResult
    public func reconnect(_ id: UUID, at url: URL) async throws -> StoreLibrarySession {
        try await exclusively { [self] in
            guard library(id) != nil else { throw LibraryManagerError.notRegistered }
            return try await performOpen(at: url, expecting: id)
        }
    }

    /// The answer "a new library" to `LibraryManagerError.copy`.
    @discardableResult
    public func openCopyAsNew(at url: URL) async throws -> StoreLibrarySession {
        try await exclusively { [self] in
            do {
                try await offMain {
                    let store = try LibraryStore.open(at: url)
                    defer { try? store.close() }
                    try store.becomeNewLibrary()
                }
            } catch {
                throw LibraryManagerError.of(error, at: url)
            }
            return try await performOpen(at: url, expecting: nil)
        }
    }

    // MARK: Changing

    /// `usesDefaultRoot`: the first library in the standard place takes the
    /// standard name, so a reinstalled App finds it.
    public func create(mode: MusicLibraryMode, in parent: URL, name: String, findsFreeName: Bool = true, usesDefaultRoot: Bool = false) async throws -> Creation {
        try await exclusively { [self] in
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw LibraryManagerError.emptyName }
            let exact = usesDefaultRoot ? defaultRoots.last : nil
            let made: (root: URL, existing: LibraryInfo?)
            do {
                made = try await offMain { try Self.make(mode: mode, in: parent, name: name, exact: exact, findsFreeName: findsFreeName) }
            } catch {
                Log.error("[LibraryManager] not created in \(parent.path): \(error)", category: .library)
                throw error is LibraryManagerError ? error : LibraryManagerError.notCreated
            }
            if let existing = made.existing { return .existing(existing, root: made.root) }
            return .created(try await performOpen(at: made.root, expecting: nil))
        }
    }

    public func rename(_ id: UUID, to name: String) async throws {
        try await exclusively { [self] in
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw LibraryManagerError.emptyName }
            guard let entry = library(id) else { throw LibraryManagerError.notRegistered }
            do {
                if let session, session.context.id == id {
                    try await session.rename(name)
                } else {
                    let root = try await place(of: entry)
                    let store = try await offMain { try LibraryStore.open(at: root) }
                    let result = await Result { try await store.renameLibrary(name) }
                    try? await offMain { try store.close() }
                    try result.get()
                }
            } catch {
                throw LibraryManagerError.of(error)
            }
            try await save { registry in
                guard var entry = registry.entry(entry.id) else { return }
                entry.displayName = name
                registry.upsert(entry)
            }
        }
    }

    /// Moves the whole folder; songs kept in place stay where they are.
    public func relocate(_ id: UUID, to parent: URL) async throws -> Relocation {
        try await exclusively { [self] in
            guard let entry = library(id) else { throw LibraryManagerError.notRegistered }
            let root = try await place(of: entry)
            let destination = parent.appendingPathComponent(root.lastPathComponent, isDirectory: true).standardizedFileURL
            if Self.isSamePlace(destination, root) { return Relocation(root: root, leftCopy: false) }
            try await offMain { try Self.check(destination) }
            guard !FileManager.default.fileExists(atPath: destination.path) else { throw LibraryManagerError.occupied(destination.path) }

            let wasOpen = session?.context.id == id
            isTransitioning = wasOpen
            defer { isTransitioning = false }
            if wasOpen { await closeSession() }
            let leftCopy: Bool
            do {
                leftCopy = try await offMain { try Self.move(root, to: destination) }
            } catch {
                Log.error("[LibraryManager] not moved \(root.path) → \(destination.path): \(error)", category: .library)
                if wasOpen { _ = try? await performOpen(at: root, expecting: id) }
                throw error as? LibraryManagerError ?? (error is LibraryLeaseError ? LibraryManagerError.of(error) : LibraryManagerError.notMoved)
            }
            let bookmark = await Self.bookmark(destination)
            try await save { registry in
                guard var entry = registry.entry(entry.id) else { return }
                entry.path = destination.path
                entry.bookmark = bookmark
                registry.upsert(entry)
            }
            if wasOpen { try await performOpen(at: destination, expecting: id) }
            return Relocation(root: destination, leftCopy: leftCopy)
        }
    }

    /// Takes a library off the list and puts its folder in the Trash.
    /// Another one opens in its place.
    public func remove(_ id: UUID) async throws {
        try await exclusively { [self] in
            guard let entry = library(id) else { throw LibraryManagerError.notRegistered }
            let found = await Self.locate(entry)
            let wasOpen = session?.context.id == id
            isTransitioning = wasOpen
            defer { isTransitioning = false }
            if wasOpen { await closeSession() }
            if let root = found.url {
                do {
                    try await offMain { try LibraryLease.acquire(libraryRoot: root).release() }
                    try await recycle(root)
                } catch {
                    if wasOpen { _ = try? await performOpen(entry) }
                    if case LibraryLeaseError.inUse = error { throw LibraryManagerError.inUse }
                    throw LibraryManagerError.notRecycled(error.localizedDescription)
                }
            }
            try await save { $0.remove(entry.id) }
            try? await offMain {
                let caches = entry.fileAreas.caches.rootURL
                if FileManager.default.fileExists(atPath: caches.path) { try FileManager.default.removeItem(at: caches) }
                try FileManager.default.removeItem(at: LibraryDerivedData.root(libraryID: entry.id))
            }
            if wasOpen { await openSuccessor(of: entry) }
        }
    }

    /// Puts the open library back to one of its backups (§15.3). Its state
    /// now is backed up first; whatever happens, the library is open again
    /// afterwards.
    public func restore(_ id: UUID, backup name: String) async throws -> LibraryStore.BackupFile? {
        try await exclusively { [self] in
            guard let session, session.context.id == id else { throw LibraryManagerError.notRegistered }
            let root = session.context.rootURL
            isTransitioning = true
            defer { isTransitioning = false }
            await closeSession()
            let result = await Result {
                try await offMain { () -> LibraryStore.BackupFile? in
                    do {
                        let store = try LibraryStore.open(at: root)
                        defer { try? store.close() }
                        guard try store.integrityProblems().isEmpty else { throw LibraryStoreError.damaged }
                        let forced = try store.restore(from: store.backup(named: name).url).forced
                        return try store.backups().first { $0.url.lastPathComponent == forced.url.lastPathComponent }
                    } catch where LibraryStoreError.isDamage(error) {
                        // Nothing can be copied into it, and a copy of it is no backup.
                        try Self.replaceDamaged(root, id: id, backup: name)
                        return nil
                    }
                }
            }
            if case .failure(let error) = result { Log.error("[LibraryManager] backup \(name) not restored: \(error)", category: .library) }
            try await performOpen(at: root, expecting: id)
            return try result.get()
        }
    }

    /// Brings back a library that no longer opens because its database is
    /// damaged. The damaged files stay in the library's `Damaged` folder.
    public func recoverDamaged(_ library: DamagedLibrary, backup name: String? = nil) async throws {
        try await exclusively { [self] in
            guard let name = name ?? library.backup?.name else { throw LibraryManagerError.damaged(library.root) }
            do {
                try await offMain { try Self.replaceDamaged(library.root, id: library.id, backup: name) }
            } catch {
                Log.error("[LibraryManager] damaged library not recovered: \(error)", category: .library)
                throw error
            }
            try await performOpen(at: library.root, expecting: library.id)
        }
    }

    private nonisolated static func replaceDamaged(_ root: URL, id: UUID?, backup name: String) throws {
        guard let backup = LibraryStore.backups(at: root).first(where: { $0.name == name }) else { throw CommandError.notFound(name) }
        let kept = try LibraryStore.replaceDamagedDatabase(at: root, with: backup.url, of: id?.uuidString)
        Log.info("[LibraryManager] damaged database replaced with backup \(name), kept at \(kept.lastPathComponent)", category: .library)
    }

    private func noteDamage(of error: any Error, expecting id: UUID?) async {
        guard case LibraryManagerError.damaged(let root) = error else { return }
        let backup = await Self.offMainValue { LibraryStore.newestUsableBackup(at: root, of: id?.uuidString) }
        damaged = DamagedLibrary(id: id, root: root, backup: backup)
    }

    /// Follows libraries moved in Finder and drops those in the Trash.
    public func reconcile() async {
        await exclusively { [self] in
            let changes = await followMoves()
            guard let session else { return }
            if let dropped = changes.dropped.first(where: { $0.uuid == session.context.id }) {
                isTransitioning = true
                defer { isTransitioning = false }
                await closeSession()
                await openSuccessor(of: dropped)
            } else if changes.moved.contains(session.context.id), let entry = library(session.context.id) {
                // Its files are looked up from the root it was opened at.
                isTransitioning = true
                defer { isTransitioning = false }
                await closeSession()
                do { try await performOpen(entry) } catch {
                    Log.error("[LibraryManager] moved library not reopened: \(error)", category: .library)
                }
            }
        }
    }

    // MARK: Inside an operation

    func exclusively<T: Sendable>(_ body: @escaping @MainActor () async throws -> T) async throws -> T {
        let previous = last
        pendingOperations += 1
        let task = Task { @MainActor in
            await previous?.value
            defer { pendingOperations -= 1 }
            return try await body()
        }
        last = Task { _ = try? await task.value }
        return try await task.value
    }

    func exclusively<T: Sendable>(_ body: @escaping @MainActor () async -> T) async -> T {
        let previous = last
        pendingOperations += 1
        let task = Task { @MainActor in
            await previous?.value
            defer { pendingOperations -= 1 }
            return await body()
        }
        last = Task { _ = await task.value }
        return await task.value
    }

    func loadRegistry() async throws {
        let url = registryURL
        registry = try await offMain {
            // A migration that stopped between its last steps ends first (§14.6).
            do { _ = try MigrationCommit.recover(registryURL: url) } catch {
                Log.error("[LibraryManager] pending migration not settled: \(error)", category: .library)
            }
            return try LibraryRegistryV2.load(url)
        }
        await findLegacyLibraries()
    }

    func save(_ change: @escaping @Sendable (inout LibraryRegistryV2) -> Void) async throws {
        let url = registryURL
        do {
            registry = try await offMain {
                var registry = try LibraryRegistryV2.load(url)
                change(&registry)
                try registry.save(url)
                return registry
            }
            await findLegacyLibraries()
        } catch {
            Log.error("[LibraryManager] list not saved: \(error)", category: .library)
            change(&registry)
            throw LibraryManagerError.registryNotSaved
        }
    }

    @discardableResult
    private func performOpen(_ entry: Entry) async throws -> StoreLibrarySession {
        try await performOpen(at: try await place(of: entry), expecting: entry.uuid)
    }

    private func place(of entry: Entry) async throws -> URL {
        guard let url = await Self.locate(entry).url else { throw LibraryManagerError.missing(entry.id) }
        return url
    }

    @discardableResult
    func performOpen(at url: URL, expecting expected: UUID?) async throws -> StoreLibrarySession {
        do {
            let opened = try await openWithoutNotingDamage(at: url, expecting: expected)
            if damaged?.root.standardizedFileURL == opened.context.rootURL.standardizedFileURL { damaged = nil }
            return opened
        } catch {
            await noteDamage(of: error, expecting: expected)
            throw error
        }
    }

    private func openWithoutNotingDamage(at url: URL, expecting expected: UUID?) async throws -> StoreLibrarySession {
        let (root, info): (URL, LibraryInfo)
        do { (root, info) = try await offMain { try Self.library(at: url) } } catch { throw LibraryManagerError.of(error, at: url) }
        guard let id = UUID(uuidString: info.id), MusicLibraryMode(rawValue: info.mode) != nil else { throw LibraryManagerError.unreadable }
        if let expected, expected != id { throw LibraryManagerError.otherLibrary }
        if let session, session.isOpen, session.context.id == id, Self.isSamePlace(session.context.rootURL, root) { return session }

        generation &+= 1
        await choices.load()
        let next = StoreLibrarySession(context: LibraryContext(id: id, rootURL: root, generation: generation), choices: choices)
        do { try await next.open(registry: registry) } catch {
            Log.error("[LibraryManager] not opened \(root.path): \(error)", category: .library)
            throw LibraryManagerError.of(error, at: root)
        }
        let wasTransitioning = isTransitioning
        isTransitioning = true
        defer { isTransitioning = wasTransitioning }
        await closeSession()
        await next.load()
        session = next
        let entry = Entry(id: info.id, instanceID: info.instanceID, displayName: info.displayName, path: root.path, mode: info.mode,
                          bookmark: await Self.bookmark(root), lastOpenedAt: Int64(Date().timeIntervalSince1970 * 1000))
        do {
            try await save { registry in
                registry.upsert(entry)
                registry.activeLibraryID = entry.id
            }
        } catch {
            onProblem?(.registryNotSaved)
        }
        next.onModeChosen = { [weak self] mode in
            try? await self?.save { registry in
                guard var known = registry.entry(info.id) else { return }
                known.mode = mode.rawValue
                registry.upsert(known)
            }
            self?.didChooseMode?()
        }
        await didOpen?(next)
        return next
    }

    private func closeSession() async {
        guard let session else { return }
        await session.quiesce()
        await willClose?()
        self.session = nil
        await session.close()
    }

    /// The active library, then the others as they were last used, then one
    /// in the standard place.
    private func openAny() async -> Launch {
        var failure: (any Error)?
        for entry in byUse(first: { [active = registry.activeLibraryID] in $0.id == active }) {
            do {
                try await performOpen(entry)
                return .opened
            } catch {
                failure = failure ?? error
            }
        }
        if let failure { return .failed(failure) }
        let roots = defaultRoots
        let library = await Self.offMainValue {
            roots.first { if case .library? = try? LibraryFolder.inspect($0) { true } else { false } }
        }
        if let library {
            do {
                try await performOpen(at: library, expecting: nil)
                return .opened
            } catch {
                return .failed(error)
            }
        }
        return legacyLibraries.contains { !$0.isMigrated } ? .needsMigration : .noLibrary
    }

    private func openSuccessor(of entry: Entry) async {
        for next in byUse(first: { $0.mode == entry.mode }) {
            if (try? await performOpen(next)) != nil { return }
        }
        guard registry.entries.isEmpty else { return }
        _ = await makeDefault()
    }

    private func byUse(first isPreferred: (Entry) -> Bool) -> [Entry] {
        registry.entries.sorted { (isPreferred($0) ? 1 : 0, $0.lastOpenedAt ?? 0) > (isPreferred($1) ? 1 : 0, $1.lastOpenedAt ?? 0) }
    }

    private func makeDefault() async -> Launch {
        guard let root = defaultRoots.last else { return .noLibrary }
        do {
            let made = try await offMain { () -> URL in
                // Whatever is in the standard place stays; the library goes beside it.
                let isFree = (try? LibraryFolder.inspect(root)) == .empty
                return try Self.make(mode: .referenced, in: root.deletingLastPathComponent(), name: "音乐资料库", exact: isFree ? root : nil,
                                     findsFreeName: true).root
            }
            try await performOpen(at: made, expecting: nil)
            return .opened
        } catch {
            Log.error("[LibraryManager] default library not made: \(error)", category: .library)
            return .failed(error is LibraryManagerError ? error : LibraryManagerError.notCreated)
        }
    }

    private func followMoves() async -> (moved: Set<UUID>, dropped: [Entry]) {
        var moved: [String: (URL, Data?)] = [:]
        var dropped: [Entry] = []
        for entry in registry.entries {
            switch await Self.locate(entry) {
            case .moved(let url): moved[entry.id] = (url, await Self.bookmark(url))
            case .trashed: dropped.append(entry)
            case .here, .missing: break
            }
        }
        guard !moved.isEmpty || !dropped.isEmpty else { return ([], []) }
        do {
            try await save { [moved, dropped] registry in
                for entry in dropped { registry.remove(entry.id) }
                for (id, place) in moved {
                    guard var entry = registry.entry(id) else { continue }
                    entry.path = place.0.path
                    entry.bookmark = place.1 ?? entry.bookmark
                    registry.upsert(entry)
                }
            }
        } catch {
            onProblem?(.registryNotSaved)
        }
        return (Set(moved.keys.compactMap(UUID.init(uuidString:))), dropped)
    }

    // MARK: Files

    private enum Place {
        case here(URL), moved(URL), trashed, missing

        var url: URL? {
            switch self {
            case .here(let url), .moved(let url): url
            case .trashed, .missing: nil
            }
        }
    }

    /// At its last path, or where its bookmark leads.
    private nonisolated static func locate(_ entry: Entry) async -> Place {
        await offMainValue {
            let root = entry.rootURL
            if isInTrash(root) { return .trashed }
            if FileManager.default.fileExists(atPath: root.appendingPathComponent("Library.sqlite").path) || !LibraryStore.backups(at: root).isEmpty {
                // Unreadable is for opening to tell.
                guard case .library(let info)? = try? LibraryFolder.inspect(root), info.id != entry.id else { return .here(root) }
            }
            guard let bookmark = entry.bookmark, let url = try? SystemBookmarkResolver().resolve(bookmark).url.standardizedFileURL,
                  case .library(let info)? = try? LibraryFolder.inspect(url), info.id == entry.id else { return .missing }
            return isInTrash(url) ? .trashed : .moved(url)
        }
    }

    private nonisolated static func bookmark(_ root: URL) async -> Data? {
        await offMainValue { try? SystemBookmarkResolver().refreshBookmark(for: root) }
    }

    public nonisolated static func offMainValue<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: body()) }
        }
    }

    nonisolated static func isInTrash(_ url: URL) -> Bool {
        let components = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        return components.contains(".Trash") || components.contains(".Trashes")
    }

    private nonisolated static func isSamePlace(_ a: URL, _ b: URL) -> Bool {
        a.resolvingSymlinksInPath().standardizedFileURL.path == b.resolvingSymlinksInPath().standardizedFileURL.path
    }

    private nonisolated static func library(at url: URL) throws -> (URL, LibraryInfo) {
        var legacy: URL?
        for root in [url, url.appendingPathComponent(LibraryPaths.rootDirectoryName), url.appendingPathComponent(LibraryPaths.legacyRootDirectoryName)] {
            let found: LibraryFolder
            do { found = try LibraryFolder.inspect(root) } catch { throw LibraryManagerError.of(error, at: root.standardizedFileURL) }
            switch found {
            case .library(let info): return (root.standardizedFileURL, info)
            case .legacy: legacy = legacy ?? root.standardizedFileURL
            case .empty, .other: break
            }
        }
        throw legacy.map(LibraryManagerError.needsMigration) ?? LibraryManagerError.noLibrary
    }

    private nonisolated static func check(_ root: URL) throws {
        switch LibraryLocation.problems(at: root).first {
        case .network: throw LibraryManagerError.network
        case .cloudSync: throw LibraryManagerError.cloudSync
        case nil: break
        }
    }

    private nonisolated static func make(mode: MusicLibraryMode, in parent: URL, name: String, exact: URL?,
                                         findsFreeName: Bool) throws -> (root: URL, existing: LibraryInfo?) {
        try check(parent)
        if case .library(let info) = try LibraryFolder.inspect(parent) { return (parent.standardizedFileURL, info) }
        let base = LibraryPaths.newLibraryDirectoryName(for: name)
        var root = exact ?? parent.appendingPathComponent(base, isDirectory: true)
        var suffix = 1
        search: while true {
            let folder = (try? LibraryFolder.inspect(root)) ?? .other
            switch folder {
            case .empty:
                break search
            case .library(let info) where !findsFreeName:
                return (root.standardizedFileURL, info)
            default:
                guard findsFreeName else { throw LibraryManagerError.occupied(root.path) }
                suffix += 1
                root = parent.appendingPathComponent("\(base) \(suffix)", isDirectory: true)
            }
        }
        let existed = FileManager.default.fileExists(atPath: root.path)
        do {
            try LibraryStore.create(at: root, name: name, mode: mode.rawValue).close()
        } catch {
            if !existed { try? FileManager.default.removeItem(at: root) }
            throw error
        }
        return (root.standardizedFileURL, nil)
    }

    /// Returns whether the old folder is left behind.
    private nonisolated static func move(_ root: URL, to destination: URL) throws -> Bool {
        let files = FileManager.default
        let lease = try LibraryLease.acquire(libraryRoot: root)
        defer { lease.release() }
        let parent = destination.deletingLastPathComponent()
        func volume(_ url: URL) throws -> (any NSObjectProtocol)? { try url.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier }
        if let from = try volume(root), let to = try volume(parent), from.isEqual(to) {
            try files.moveItem(at: root, to: destination)
            return false
        }
        let staging = parent.appendingPathComponent(".muci-relocating-\(UUID().uuidString)", isDirectory: true)
        do {
            try files.copyItem(at: root, to: staging)
            guard try sizes(staging) == sizes(root) else { throw LibraryManagerError.notMoved }
            try files.moveItem(at: staging, to: destination)
        } catch {
            try? files.removeItem(at: staging)
            throw error
        }
        return true
    }

    private nonisolated static func sizes(_ root: URL) throws -> [String: Int] {
        var result: [String: Int] = [:]
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        let base = root.standardizedFileURL.path.count
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys)) else { throw LibraryManagerError.notMoved }
        for case let url as URL in walker {
            let values = try url.resourceValues(forKeys: keys)
            guard values.isRegularFile == true, !url.lastPathComponent.hasPrefix("._") else { continue }
            result[String(url.standardizedFileURL.path.dropFirst(base))] = values.fileSize ?? 0
        }
        return result
    }
}

private extension Result where Failure == any Error {
    init(_ body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}
