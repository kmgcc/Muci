//
//  StoreDownloadService.swift
//  kmgccc_player
//
//  Fetches the songs of servers that a library keeps as files: those asked
//  for by name, those of followed playlists and, if set, liked ones. One at a
//  time, when the app's background scheduler has room, and after whatever
//  playback needs. The files are in the library's folder.
//

import Foundation
import MuciAudio
import MuciBackgroundWork
import MuciFoundation
import MuciLibraryStore
import MuciModels
import MusicSources
import Observation
import PluginKit

@MainActor
@Observable
public final class StoreDownloadService: BackgroundWorkSource {
    /// The song on its way.
    public struct Arriving: Equatable {
        public var trackID: String
        public var received: Int64 = 0
        public var total: Int64
    }

    public private(set) var downloads = ServerDownloads()
    public private(set) var arriving: Arriving?
    /// The disk is too full to go on.
    public private(set) var needsSpace = false

    /// Songs without a download that the cache holds, until others need the room.
    private var cached: Set<String> = []

    @ObservationIgnored var onFailure: ((SkippedSongs.Song) -> Void)?
    /// What the listener asked for is here, all of it.
    @ObservationIgnored var onArrival: (([SkippedSongs.Song]) -> Void)?

    @ObservationIgnored public nonisolated let sourceID: String
    @ObservationIgnored public nonisolated let domain = BackgroundWorkDomain.songDownloads
    @ObservationIgnored public nonisolated let resources = BackgroundWorkResources.network
    @ObservationIgnored public let owner: BackgroundWorkOwner

    @ObservationIgnored private weak var session: StoreLibrarySession?
    @ObservationIgnored private weak var scheduler: BackgroundWorkScheduler?
    @ObservationIgnored private let sources: RemoteSourceRegistry
    @ObservationIgnored private let files: RemoteAudioFiles
    @ObservationIgnored private let folder: URL
    /// Playback waits for the network itself.
    @ObservationIgnored private let isPlaybackLoading: @MainActor () -> Bool
    /// Observed, so that menus and marks follow a song's download.
    private var states: [String: ServerDownload] = [:]
    @ObservationIgnored private var knownFiles: Set<String> = []
    /// Servers that did not answer, and when to ask again.
    @ObservationIgnored private var resting: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var following: Task<Void, Never>?
    @ObservationIgnored private var updating: Task<Void, Never>?
    @ObservationIgnored private var needsUpdate = false
    @ObservationIgnored private var waking: Task<Void, Never>?
    /// Asks again once playback may have let go of the network.
    @ObservationIgnored private var yielding: Task<Void, Never>?
    @ObservationIgnored private var isStopped = false
    @ObservationIgnored private let watcher = UUID()
    @ObservationIgnored private var looking: Task<Void, Never>?
    @ObservationIgnored private var needsLook = false
    /// Chosen by the listener and on their way. Liked songs, and those that
    /// join a playlist later, come without a word.
    @ObservationIgnored private var asked: Set<String> = []
    @ObservationIgnored private var arrivedOfAsked: [SkippedSongs.Song] = []
    @ObservationIgnored private var hasFailedOfAsked = false

    private nonisolated static let partialPrefix = ".arriving-"
    private static let restTime: Duration = .seconds(60)

    init(session: StoreLibrarySession, sources: RemoteSourceRegistry, files: RemoteAudioFiles = .shared, owner: BackgroundWorkOwner,
         scheduler: BackgroundWorkScheduler, isPlaybackLoading: @escaping @MainActor () -> Bool = { false }) {
        self.session = session
        self.sources = sources
        self.files = files
        self.owner = owner
        self.scheduler = scheduler
        self.isPlaybackLoading = isPlaybackLoading
        folder = session.context.rootURL.appendingPathComponent("Downloads", isDirectory: true)
        sourceID = "downloads:\(session.context.id.uuidString)"
    }

    func start() async {
        guard let store = session?.store, !isStopped else { return }
        let changes = store.changes.subscribe()
        await settleFiles()
        guard !isStopped else { return changes.cancel() }
        following = Task { [weak self] in
            await withTaskCancellationHandler {
                while let event = await changes.next() {
                    if case .batch(let batch) = event, batch.stats.isEmpty, batch.playlists.isEmpty, batch.playlistEntries.isEmpty,
                       batch.sources.isEmpty, batch.tracksDeleted.isEmpty { continue }
                    self?.update()
                }
            } onCancel: { changes.cancel() }
        }
        scheduler?.register(self)
        update()
        files.watch(watcher) { [weak self] in Task { @MainActor [weak self] in self?.lookAtCache() } }
        lookAtCache()
    }

    func stop() async {
        isStopped = true
        scheduler?.unregister(sourceID: sourceID)
        waking?.cancel()
        yielding?.cancel()
        files.watch(watcher, nil)
        for task in [following, updating, looking].compactMap({ $0 }) {
            task.cancel()
            await task.value
        }
        files.setDownloads([:])
    }

    // MARK: Asking

    public func request(_ tracks: [String]) async throws {
        try await session?.write { try await $0.requestDownloads(tracks) }
        asked.formUnion(tracks)
        // Until the list is read again.
        for track in tracks { states[track]?.problem = nil }
    }

    public func remove(_ tracks: [String]) async throws {
        try await session?.write { try await $0.removeDownloads(tracks) }
        for track in tracks { states[track] = nil }
        asked.subtract(tracks)
        settleAsked()
    }

    /// `songs`: those of the playlist that are not here yet.
    public func follow(playlist: String, _ follows: Bool, songs: [String] = []) async throws {
        let liked = AppSettings.shared.downloadsLikedSongs
        try await session?.write { try await $0.setPlaylistDownloads(playlist, follows, liked: liked) }
        if follows { asked.formUnion(songs) }
    }

    /// Says what arrived once nothing asked for is on its way. Failures have
    /// been reported by then, and are what matters.
    private func settleAsked() {
        // One the list does not have yet was asked for just now.
        guard !asked.contains(where: { states[$0]?.isWaiting != false }) else { return }
        let songs = arrivedOfAsked, hasFailed = hasFailedOfAsked
        asked = []
        arrivedOfAsked = []
        hasFailedOfAsked = false
        if !songs.isEmpty, !hasFailed { onArrival?(songs) }
    }

    /// The song's download, asked for or done.
    public func state(of track: String) -> ServerDownload? { states[track] }

    public enum Mark: Equatable {
        /// How much of it is here, 0 to 1.
        case arriving(Double)
        case waiting
        case done
        case failed(String)
        /// Plays without the server as well, though not for good.
        case cached
    }

    /// What a list shows for the song; nil when only the server has it.
    public func mark(of track: String) -> Mark? {
        guard let song = states[track] else { return cached.contains(track) ? .cached : nil }
        if song.isWaiting { return arriving?.trackID == track ? .arriving(arrivingFraction) : .waiting }
        if song.fileName != nil { return .done }
        return .failed(song.problemText ?? "服务器上已没有这首歌")
    }

    public var arrivingFraction: Double {
        guard let arriving, arriving.total > 0 else { return 0 }
        return min(1, Double(arriving.received) / Double(arriving.total))
    }

    public var waiting: [ServerDownload] { downloads.songs.filter(\.isWaiting) }
    public var failed: [ServerDownload] { downloads.songs.filter { $0.problem != nil } }
    public var arrivedCount: Int { downloads.songs.count { $0.fileName != nil } }

    // MARK: Keeping up

    /// Reads what is wanted again, a moment after the last change.
    public func update() {
        guard !isStopped else { return }
        needsUpdate = true
        guard updating == nil else { return }
        updating = Task { [weak self] in
            while let self, !Task.isCancelled, self.needsUpdate {
                self.needsUpdate = false
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { break }
                await self.read()
            }
            self?.updating = nil
        }
    }

    /// Finds out which songs the cache holds, a moment after it changed.
    private func lookAtCache() {
        guard !isStopped else { return }
        needsLook = true
        guard looking == nil else { return }
        looking = Task { [weak self] in
            while let self, !Task.isCancelled, self.needsLook {
                self.needsLook = false
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled, let session = self.session else { break }
                let files = self.files
                let found = try? await session.read { store -> Set<String> in
                    var tracks: [RemoteTrackID: String] = [:]
                    let held = try files.cachedSongs {
                        tracks = Dictionary(try store.serverSongItems().map {
                            (RemoteTrackID(source: SourceInstanceID($0.serverID), item: $0.itemID), $0.trackID)
                        }) { first, _ in first }
                        return Array(tracks.keys)
                    }
                    return Set(held.compactMap { tracks[$0] })
                }
                if let found, found != self.cached { self.cached = found }
            }
            self?.looking = nil
        }
    }

    private func read() async {
        guard let session else { return }
        let liked = AppSettings.shared.downloadsLikedSongs
        do {
            try await session.write { try await $0.followDownloads(liked: liked) }
            let known = knownFiles
            show(try await session.read { try $0.serverDownloads().value }, known: known)
        } catch {
            if !(error is StoreLibrarySessionError) { Log.error("[Downloads] not read: \(error)", category: .library) }
        }
    }

    /// `known`: the files there were before the list was read. A song that
    /// arrived meanwhile is not in the list yet, and its file stays.
    private func show(_ value: ServerDownloads, known: Set<String> = []) {
        guard !isStopped else { return }
        if downloads != value {
            downloads = value
            states = Dictionary(value.songs.map { ($0.trackID, $0) }) { first, _ in first }
        }
        let folder = folder
        files.setDownloads(Dictionary(value.songs.compactMap { song in
            song.fileName.map { (song.remote, folder.appendingPathComponent($0)) }
        }) { first, _ in first })
        let names = Set(value.songs.compactMap(\.fileName)), dropped = known.subtracting(names)
        knownFiles = knownFiles.subtracting(known).union(names)
        if !needsUpdate { asked.formIntersection(states.keys) }
        settleAsked()
        if !dropped.isEmpty {
            Task.detached(priority: .utility) {
                for name in dropped { try? FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
            }
        }
        scheduler?.noteWorkAvailable()
    }

    /// Brings the folder and the library's list into step after a launch.
    private func settleFiles() async {
        guard let session else { return }
        let folder = folder
        do {
            let value = try await session.read { try $0.serverDownloads().value }
            let names = Set(value.songs.compactMap { $0.fileName?.precomposedStringWithCanonicalMapping })
            let lost = try await offMain { () -> [String] in
                let manager = FileManager.default
                let present = Set(((try? manager.contentsOfDirectory(atPath: folder.path)) ?? []).map(\.precomposedStringWithCanonicalMapping))
                for name in present where name.hasPrefix(Self.partialPrefix) {
                    try? manager.removeItem(at: folder.appendingPathComponent(name))
                }
                // Nobody's any more; the trash, as somebody may have put them there.
                for name in present where !name.hasPrefix(".") && !names.contains(name) {
                    try? manager.trashItem(at: folder.appendingPathComponent(name), resultingItemURL: nil)
                }
                return names.subtracting(present).sorted()
            }
            if !lost.isEmpty { try await session.write { try await $0.downloadsLost(lost) } }
            show(try await session.read { try $0.serverDownloads().value })
        } catch {
            if !(error is StoreLibrarySessionError) { Log.error("[Downloads] folder not read: \(error)", category: .library) }
        }
    }

    // MARK: The scheduler

    public var progress: BackgroundWorkProgress {
        BackgroundWorkProgress(completed: arrivedCount, failed: failed.count, remaining: waiting.count)
    }

    /// A server answers, or there may be room again.
    func wake() {
        guard !isStopped else { return }
        resting = [:]
        needsSpace = false
        scheduler?.noteWorkAvailable()
    }

    private func next(excluding: Set<String>) -> ServerDownload? {
        guard !isStopped, arriving == nil, !needsSpace else { return nil }
        let song = downloads.songs.first {
            $0.isWaiting && !excluding.contains($0.trackID) && sources.canStandIn(SourceInstanceID($0.serverID))
                && resting[$0.serverID].map { $0 < .now } != false
        }
        guard song != nil, isPlaybackLoading() else { return song }
        if yielding == nil {
            yielding = Task { [weak self] in
                try? await Task.sleep(for: .seconds(3))
                self?.yielding = nil
                if !Task.isCancelled { self?.scheduler?.noteWorkAvailable() }
            }
        }
        return nil
    }

    public func hasWork(priority: BackgroundWorkPriority, excluding: Set<String>) -> Bool {
        priority == .upcoming && next(excluding: excluding) != nil
    }

    public func nextUnit(priority: BackgroundWorkPriority, excluding: Set<String>) -> BackgroundWorkUnit? {
        guard priority == .upcoming, let song = next(excluding: excluding) else { return nil }
        arriving = Arriving(trackID: song.trackID, total: song.bytes)
        return BackgroundWorkUnit(id: song.trackID, priority: priority) { [weak self] context in
            await self?.fetch(song, context) ?? .cancelled
        }
    }

    public func unitDidEnd(unitID: String, outcome: BackgroundWorkOutcome) {
        arriving = nil
        // The list says what is next once it has been read again.
        if outcome != .cancelled { update() }
    }

    private func wakeLater(after time: Duration = StoreDownloadService.restTime) {
        waking?.cancel()
        waking = Task { [weak self] in
            try? await Task.sleep(for: time)
            if !Task.isCancelled { self?.wake() }
        }
    }

    // MARK: One song

    private enum Trouble: Error { case space }

    private func fetch(_ song: ServerDownload, _ context: BackgroundWorkContext) async -> BackgroundWorkOutcome {
        guard let session else { return .cancelled }
        do {
            let name = try await bring(song, context)
            let kept = try await session.write {
                try await $0.downloadArrived(song.itemID, server: song.serverID, fileName: name, listedBytes: song.bytes)
            }
            guard kept else {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
                return .cancelled
            }
            // From here on the download is what plays.
            files.drop(song.remote)
            knownFiles.insert(name)
            // Until the list is read again.
            states[song.trackID]?.fileName = name
            states[song.trackID]?.isOutdated = false
            if asked.contains(song.trackID), let id = UUID(uuidString: song.trackID) {
                arrivedOfAsked.append(.init(id: id, title: song.title, artist: song.artist, reason: ""))
            }
            settleAsked()
            return .completed
        } catch is CancellationError {
            return .cancelled
        } catch Trouble.space {
            needsSpace = true
            wakeLater(after: .seconds(300))
            return .cancelled
        } catch {
            guard !context.isCancelled, !(error is StoreLibrarySessionError) else { return .cancelled }
            let reason = RemoteAudioError(error)
            Log.warning("[Downloads] not fetched: \(error)", category: .library)
            if reason.concernsSource || error as? RemoteAudioFile.Failure == .changed || error as? RemoteAudioFile.Failure == .interrupted {
                resting[song.serverID] = .now + Self.restTime
                wakeLater()
                return .cancelled
            }
            try? await session.write { try await $0.downloadFailed(song.itemID, server: song.serverID, problem: reason.rawValue) }
            if let id = UUID(uuidString: song.trackID) {
                onFailure?(.init(id: id, title: song.title, artist: song.artist, reason: reason.localizedDescription))
            }
            states[song.trackID]?.problem = reason.rawValue
            if asked.contains(song.trackID) { hasFailedOfAsked = true }
            settleAsked()
            return .failed(reason.rawValue)
        }
    }

    /// Puts the whole song into the folder and returns the file's name.
    private func bring(_ song: ServerDownload, _ context: BackgroundWorkContext) async throws -> String {
        let folder = folder, files = files, remote = song.remote
        let partial = folder.appendingPathComponent(Self.partialPrefix + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: partial) }
        let isCopied = try await offMain { () -> Bool in
            try Self.prepare(folder)
            if let free = RemoteAudioFiles.freeSpace(at: folder), free - song.bytes < RemoteAudioFiles.sparedDiskSpace { throw Trouble.space }
            // Heard already: the cache has it.
            guard let cached = files.cached(remote), song.bytes == 0 || Self.size(of: cached) == song.bytes else { return false }
            return (try? FileManager.default.copyItem(at: cached, to: partial)) != nil
        }
        if !isCopied { try await receive(song, into: partial, context) }
        try await context.checkpoint()
        return try await offMain {
            let name = Self.fileName(for: song, in: folder)
            try FileManager.default.moveItem(at: partial, to: folder.appendingPathComponent(name))
            return name
        }
    }

    private func receive(_ song: ServerDownload, into file: URL, _ context: BackgroundWorkContext) async throws {
        let audio = try sources.audio(of: song.remote, quality: .original, into: file)
        defer { audio.close() }
        while !audio.isComplete {
            if context.isCancelled || isStopped { throw CancellationError() }
            try Task.checkCancellation()
            // Let go of meanwhile.
            guard states[song.trackID]?.isWaiting == true else { throw CancellationError() }
            if let audio = audio as? RemoteAudioFile {
                if let problem = audio.problem {
                    if problem == .storage { throw Trouble.space }
                    throw problem
                }
                let received = audio.receivedBytes
                if arriving?.received != received { arriving?.received = received }
            }
            audio.setPaused(context.isPaused || isPlaybackLoading())
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    private nonisolated static func prepare(_ folder: URL) throws {
        guard !FileManager.default.fileExists(atPath: folder.path) else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var folder = folder, values = URLResourceValues()
        // The servers have these songs; Time Machine need not.
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
    }

    private nonisolated static func size(of file: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value
    }

    /// Named after the song, so the folder can be read.
    nonisolated static func fileName(for song: ServerDownload, in folder: URL) -> String {
        let title = [song.artist, song.title].filter { !$0.isEmpty }.joined(separator: " - ")
        let clean = String(title.precomposedStringWithCanonicalMapping.map { "/:\\".contains($0) || $0.isNewline ? "_" : $0 }).trimmingCharacters(in: .whitespaces.union(["."]))
        // File names end at 255 bytes.
        var base = clean
        while base.utf8.count > 180 { base.removeLast() }
        if base.isEmpty { base = "Song" }
        let type = (song.format ?? "").lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        let ending = type.isEmpty ? "" : "." + type
        var name = base + ending, number = 2
        while FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) {
            name = "\(base) \(number)\(ending)"
            number += 1
        }
        return name
    }
}

nonisolated extension ServerDownload {
    var remote: RemoteTrackID { RemoteTrackID(source: SourceInstanceID(serverID), item: itemID) }

    /// Why it did not arrive, in words.
    var problemText: String? {
        problem.map { (RemoteAudioError(rawValue: $0) ?? .unplayable).localizedDescription }
    }
}
