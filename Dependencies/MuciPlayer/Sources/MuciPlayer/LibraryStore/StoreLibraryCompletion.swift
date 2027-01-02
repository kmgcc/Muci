//
//  StoreLibraryCompletion.swift
//  kmgccc_player
//
//  The listener's pass over the whole library (全库补全): details, covers and
//  lyrics song by song, then catalog details and motion artwork a few at a
//  time. What is found is written at once, so stopping keeps it.
//

import Foundation
import MuciFoundation
import MuciLibraryStore
import MuciMetadata
import Observation

public struct LibraryCompletionOptions: Equatable, Sendable {
    public var fillMetadata = true
    public var fillLyrics = true
    public var fillMotionArtwork = true

    public nonisolated init(fillMetadata: Bool = true, fillLyrics: Bool = true, fillMotionArtwork: Bool = true) {
        self.fillMetadata = fillMetadata
        self.fillLyrics = fillLyrics
        self.fillMotionArtwork = fillMotionArtwork
    }

    public var hasSelection: Bool {
        fillMetadata || fillLyrics || fillMotionArtwork
    }
}

public struct LibraryCompletionProgressEvent: Identifiable, Sendable {
    public let id = UUID()
    public let title: String
    public let detail: String
}

public enum LibraryCompletionPhase: String, Sendable {
    case idle
    case scanning
    case metadata
    case lyrics
    case motionArtwork
    case cancelled
    case completed

    public var title: String {
        switch self {
        case .idle: return "等待开始"
        case .scanning: return "正在扫描本地曲库"
        case .metadata: return "正在补全缺失元数据"
        case .lyrics: return "正在补全缺失歌词"
        case .motionArtwork: return "正在按专辑补全动态封面"
        case .cancelled: return "已取消"
        case .completed: return "已完成"
        }
    }
}

public struct LibraryCompletionProgress: Sendable {
    public let phase: LibraryCompletionPhase
    public let processedCount: Int
    public let totalCount: Int
    public let currentTrackTitle: String?
    public let currentArtist: String?
    public let currentAlbum: String?
    public let currentTaskLabel: String?
    public let recentEvents: [LibraryCompletionProgressEvent]
    public let detail: String

    init(
        phase: LibraryCompletionPhase,
        processedCount: Int,
        totalCount: Int,
        currentTrackTitle: String?,
        currentArtist: String? = nil,
        currentAlbum: String? = nil,
        currentTaskLabel: String? = nil,
        recentEvents: [LibraryCompletionProgressEvent] = [],
        detail: String
    ) {
        self.phase = phase
        self.processedCount = processedCount
        self.totalCount = totalCount
        self.currentTrackTitle = currentTrackTitle
        self.currentArtist = currentArtist
        self.currentAlbum = currentAlbum
        self.currentTaskLabel = currentTaskLabel
        self.recentEvents = recentEvents
        self.detail = detail
    }

    static let idle = LibraryCompletionProgress(
        phase: .idle,
        processedCount: 0,
        totalCount: 0,
        currentTrackTitle: nil,
        currentArtist: nil,
        currentAlbum: nil,
        currentTaskLabel: nil,
        recentEvents: [],
        detail: "等待开始"
    )

    public var fractionCompleted: Double {
        guard totalCount > 0 else { return 0 }
        return min(1, max(0, Double(processedCount) / Double(totalCount)))
    }
}

public struct LibraryCompletionFailure: Identifiable, Sendable {
    public let id = UUID()
    /// The songs it concerns, to edit by hand.
    public let trackIDs: [UUID]
    public let title: String
    public let reason: String
}

public struct LibraryCompletionResult: Sendable {
    public let processedTrackCount: Int
    public let metadataItemsFilledCount: Int
    public let lyricsFilledTrackCount: Int
    public var motionArtworkAlbumCount = 0
    public var motionArtworkTrackCount = 0
    public let skippedExistingDataCount: Int
    public let failureCount: Int
    public let failures: [LibraryCompletionFailure]
    let updatedTrackIDs: [UUID]
    public let cancelled: Bool
}

@MainActor
@Observable
public final class StoreLibraryCompletion {
    public enum Stage: Equatable {
        case selection
        case running
        case result
    }

    public private(set) var stage: Stage = .selection
    public private(set) var options = LibraryCompletionOptions()
    public private(set) var progress: LibraryCompletionProgress = .idle
    public private(set) var result: LibraryCompletionResult?
    public private(set) var isStopping = false
    public private(set) var showsInSidebar = false
    public private(set) var isClosed = false

    @ObservationIgnored private let session: StoreLibrarySession
    @ObservationIgnored private let lookups: StoreEnrichmentLookups
    @ObservationIgnored private let service: MusicEnrichmentService
    @ObservationIgnored private let enrichment: StoreImportEnrichment
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var pass = Pass()

    private static let shownEvents = 4
    private static let keptCovers = 8
    /// A pass the listener started runs several items at once.
    private static let parallelLimit = 4

    /// One run's counts and what it need not ask for twice.
    private struct Pass {
        var processed = 0, metadata = 0, lyrics = 0, skipped = 0, motionAlbums = 0, motionTracks = 0
        var failures: [LibraryCompletionFailure] = []
        var updated: Set<UUID> = []
        var events: [LibraryCompletionProgressEvent] = []
        var entities: Set<JobTarget> = []
        /// Covers of the last albums; nil: none was found.
        var covers: [(album: String, cover: Data?)] = []
    }

    init(session: StoreLibrarySession, services: LibraryCacheServices, enrichment: StoreImportEnrichment) {
        self.session = session
        self.enrichment = enrichment
        service = services.musicEnrichmentService
        lookups = StoreEnrichmentLookups(session: session, services: services)
    }

    // MARK: Control

    public func start(options: LibraryCompletionOptions) {
        guard !isClosed, stage == .selection, options.hasSelection else { return }
        self.options = options
        pass = Pass()
        report(.scanning, 0, 0, detail: "正在扫描本地曲库")
        stage = .running
        task = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            let result = await self.run(options)
            self.task = nil
            self.pass = Pass()
            guard !self.isClosed else { return }
            self.result = result
            self.isStopping = false
            self.stage = .result
        }
    }

    public func continueInBackground() {
        guard !isClosed, stage != .selection else { return }
        showsInSidebar = true
    }

    /// Starts nothing new and lets the current lookup save its result.
    public func requestStop() {
        guard !isClosed, stage == .running else { return }
        isStopping = true
    }

    public func dismissResult() {
        guard stage == .result else { return }
        showsInSidebar = false
        result = nil
        progress = .idle
        stage = .selection
    }

    func close() async {
        isClosed = true
        showsInSidebar = false
        task?.cancel()
        await task?.value
        result = nil
        progress = .idle
        stage = .selection
    }

    private var shouldStop: Bool { isStopping || isClosed || Task.isCancelled }

    // MARK: The pass

    private func run(_ options: LibraryCompletionOptions) async -> LibraryCompletionResult {
        var ids: [String] = []
        do {
            ids = try await session.read { try $0.trackIDs(scope: .all, sort: .title).value }
            report(.scanning, 0, ids.count, detail: "已读取本地曲库，共 \(ids.count) 首")
            if options.fillMetadata || options.fillLyrics {
                for (index, id) in ids.enumerated() {
                    if shouldStop { break }
                    try await complete(id, index, ids.count, options)
                    pass.processed += 1
                }
            } else {
                pass.processed = ids.count
            }
            if options.fillMetadata, !shouldStop { try await completeCatalog(ids) }
            if options.fillMotionArtwork, !shouldStop { try await completeMotion(ids) }
        } catch {
            if !shouldStop { Log.error("[LibraryCompletion] ended early: \(error)", category: .library) }
            isStopping = true
        }
        let isStopped = shouldStop
        if isStopped {
            report(.cancelled, pass.processed, ids.count, detail: "已取消，已完成的写入会保留")
        } else {
            report(.completed, ids.count, ids.count, detail: "全库补全任务完成")
        }
        return LibraryCompletionResult(
            processedTrackCount: pass.processed, metadataItemsFilledCount: pass.metadata, lyricsFilledTrackCount: pass.lyrics,
            motionArtworkAlbumCount: pass.motionAlbums, motionArtworkTrackCount: pass.motionTracks,
            skippedExistingDataCount: pass.skipped, failureCount: pass.failures.count, failures: pass.failures,
            updatedTrackIDs: pass.updated.sorted { $0.uuidString < $1.uuidString }, cancelled: isStopped)
    }

    private func complete(_ id: String, _ index: Int, _ total: Int, _ options: LibraryCompletionOptions) async throws {
        guard var track = try await session.read({ try $0.enrichmentTrack(id) }) else { return }
        // An import looks its own songs up; what it leaves is done here.
        if let uuid = UUID(uuidString: id), enrichment.isWorking(on: uuid) {
            report(options.fillMetadata ? .metadata : .lyrics, index, total, track, label: "等待导入补全", detail: "等待导入补全")
            while enrichment.isWorking(on: uuid) {
                try await Task.sleep(for: .milliseconds(200))
                if shouldStop { return }
            }
            guard let fresh = try await session.read({ try $0.enrichmentTrack(id) }) else { return }
            track = fresh
        }
        if options.fillMetadata {
            try await completeDetails(track, index, total)
            if shouldStop { return }
            // The album may have just been named.
            guard let fresh = try await session.read({ try $0.enrichmentTrack(id) }) else { return }
            track = fresh
        }
        if options.fillLyrics {
            report(.lyrics, index, total, track, label: "歌词", detail: "正在检查歌词")
            if StoreEnrichmentLookups.wantsLyrics(track) {
                let outcome = await attempt(track, "歌词") { try await self.lookups.lyrics(track) }
                if case .written = outcome {
                    pass.lyrics += 1
                    note("歌词", "已找到歌词", .lyrics, index, total, track)
                }
            } else {
                pass.skipped += 1
            }
        }
        report(options.fillLyrics ? .lyrics : .metadata, index + 1, total, track, detail: "已处理 \(index + 1) / \(total)")
    }

    private func completeDetails(_ track: EnrichmentTrack, _ index: Int, _ total: Int) async throws {
        report(.metadata, index, total, track, label: "歌曲信息", detail: "正在检查歌曲信息")
        pass.skipped += 7 - track.missing.count - (track.qqMusicSongMid == nil ? 1 : 0) + (track.artwork == nil ? 0 : 1)
        let details = await attempt(track, "歌曲信息") { try await self.lookups.metadata(track) }
        if case .written(let filled) = details {
            pass.metadata += filled
            note("歌曲信息", "补全 \(filled) 项内容", .metadata, index, total, track)
        }
        if shouldStop { return }
        if track.artwork == nil, !track.artworkCleared {
            report(.metadata, index, total, track, label: "封面", detail: "封面")
            let outcome = await attempt(track, "封面") { try await self.cover(track) }
            if case .written = outcome {
                pass.metadata += 1
                note("封面", "已找到歌曲封面", .metadata, index, total, track)
            }
        }
        let targets = try await session.read { store in
            try (track.albumID.map { [JobTarget.album($0)] } ?? []) + store.enrichmentEntities(ofTracks: [track.id]).filter { $0.type != "album" }
        }
        for target in targets.sorted(by: { $0.type > $1.type }) where pass.entities.insert(target).inserted {
            if shouldStop { return }
            guard let entity = try await session.read({ try $0.enrichmentEntity(target) }) else { continue }
            let isAlbum = target.type == "album"
            let label = isAlbum ? "专辑信息" : "歌手信息", picture = isAlbum ? "专辑封面" : "歌手封面"
            report(.metadata, index, total, track, label: label, detail: label)
            let found = await attempt(track, label) { try await self.lookups.information(entity) }
            if case .written(let filled) = found {
                pass.metadata += filled
                note(label, "补全 \(filled) 项内容", .metadata, index, total, track)
            }
            guard !shouldStop, entity.artwork == nil else { continue }
            report(.metadata, index, total, track, label: picture, detail: picture)
            let drawn = await attempt(track, picture) { try await self.lookups.artwork(entity) }
            if case .written = drawn {
                pass.metadata += 1
                note(picture, "已找到\(picture)", .metadata, index, total, track)
            }
        }
    }

    /// Songs of one album and artist share their lookup, as long as they
    /// have the same cover now or none.
    private func cover(_ track: EnrichmentTrack) async throws -> StoreEnrichmentLookups.Outcome {
        guard let track = try await lookups.settled(track) else { return .failed("音乐服务器暂时无法连接") }
        guard !LibraryNormalization.isUnknownAlbum(track.album) else { return try await lookups.cover(track) }
        let album = LibraryNormalization.normalizeArtist(track.artist) + "\u{1F}" + LibraryNormalization.normalizedAlbumKey(album: track.album)
            + "\u{1F}" + (track.artwork?.hash ?? "")
        // A song that has some cover lacks nothing.
        let nothing: StoreEnrichmentLookups.Outcome = track.artwork == nil ? .nothingFound : .unneeded
        if let known = pass.covers.first(where: { $0.album == album }) {
            guard let cover = known.cover else { return nothing }
            return try await lookups.cover(track, found: cover)
        }
        let found: Data?
        switch await lookups.fetchCover(track) {
        case .completed(let data): found = data
        case .noResults: found = nil
        case .failed(let message): return .failed(message)
        }
        pass.covers.append((album, found))
        if pass.covers.count > Self.keptCovers { pass.covers.removeFirst() }
        guard let found else { return nothing }
        return try await lookups.cover(track, found: found)
    }

    private func attempt(_ track: EnrichmentTrack, _ label: String,
                         _ look: () async throws -> StoreEnrichmentLookups.Outcome) async -> StoreEnrichmentLookups.Outcome {
        let outcome: StoreEnrichmentLookups.Outcome
        do { outcome = try await look() } catch {
            if !(error is CancellationError), !isClosed {
                Log.error("[LibraryCompletion] \(label) not saved: \(error)", category: .library)
                fail([track.id], track.title, "\(label)保存失败")
            }
            return .unneeded
        }
        switch outcome {
        case .written: if let id = UUID(uuidString: track.id) { pass.updated.insert(id) }
        case .nothingFound: fail([track.id], track.title, "暂未找到\(label)")
        case .failed: fail([track.id], track.title, "暂未补全\(label)")
        case .unneeded: break
        }
        return outcome
    }

    // MARK: Catalog details and motion artwork

    private struct Item: Sendable {
        var tracks: [EnrichmentTrack]
        var title: String
        var artist: String
    }

    private func completeCatalog(_ ids: [String]) async throws {
        let service = self.service
        try await runParallel(ids.map { [$0] }, .metadata, "歌曲资料", title: \.title) { item in
            _ = try await service.completeIndependently(query: LibraryMusicEnrichmentStore.query(item.tracks[0]), includeMotion: false)
        }
    }

    private func completeMotion(_ ids: [String]) async throws {
        let groups = try await session.read { store -> [[String]] in
            var order: [String] = [], albums: [String: [String]] = [:]
            for start in stride(from: 0, to: ids.count, by: 500) {
                for track in try store.enrichmentTracks(Array(ids[start..<min(start + 500, ids.count)])) {
                    let key = track.albumID ?? track.id
                    if albums[key] == nil { order.append(key) }
                    albums[key, default: []].append(track.id)
                }
            }
            return order.compactMap { albums[$0] }
        }
        let service = self.service, session = self.session
        try await runParallel(groups, .motionArtwork, "动态封面", title: { $0.album.isEmpty ? $0.title : $0.album }) { item in
            let id = item.tracks[0].id
            let had = try await session.read { try $0.enrichmentMotion(id).map { !$0.track.isEmpty || !$0.album.isEmpty } } ?? true
            _ = try await service.completeAlbumMotion(queries: item.tracks.map(LibraryMusicEnrichmentStore.query))
            guard !had, try await session.read({ try $0.enrichmentMotion(id).map { !$0.track.isEmpty || !$0.album.isEmpty } }) == true else { return }
            self.pass.motionAlbums += 1
            self.pass.motionTracks += item.tracks.count
            self.pass.updated.formUnion(item.tracks.compactMap { UUID(uuidString: $0.id) })
        }
    }

    private func runParallel(_ groups: [[String]], _ phase: LibraryCompletionPhase, _ label: String, title: @escaping (EnrichmentTrack) -> String,
                             work: @escaping @MainActor (Item) async throws -> Void) async throws {
        var finished = 0
        var pending = groups.makeIterator()
        func next() async throws -> Item? {
            while !shouldStop, let ids = pending.next() {
                let tracks = try await session.read { try $0.enrichmentTracks(ids) }
                if let first = tracks.first { return Item(tracks: tracks, title: title(first), artist: first.albumArtist ?? first.artist) }
                finished += 1
            }
            return nil
        }
        try await withThrowingTaskGroup(of: (Item, String?).self) { group in
            for _ in 0..<Self.parallelLimit {
                guard let item = try await next() else { break }
                group.addTask { await Self.attempt(item, label, work) }
            }
            for try await (item, reason) in group {
                finished += 1
                if let reason { fail(item.tracks.map(\.id), item.title, reason) }
                progress = LibraryCompletionProgress(
                    phase: phase, processedCount: finished, totalCount: groups.count, currentTrackTitle: item.title, currentArtist: item.artist,
                    currentAlbum: item.tracks[0].album, currentTaskLabel: label, recentEvents: pass.events, detail: "已处理 \(finished) / \(groups.count)")
                if let item = try await next() { group.addTask { await Self.attempt(item, label, work) } }
            }
        }
    }

    /// Nothing found is not a failure; only trouble the listener can act on
    /// is listed.
    private static func attempt(_ item: Item, _ label: String, _ work: @MainActor (Item) async throws -> Void) async -> (Item, String?) {
        do {
            try await work(item)
            return (item, nil)
        } catch is CancellationError {
            return (item, nil)
        } catch {
            return (item, MusicEnrichmentHelperError.isRetryable(error) ? "\(label)联网失败，稍后再试" : "暂未补全\(label)")
        }
    }

    // MARK: Progress

    private func fail(_ ids: [String], _ title: String, _ reason: String) {
        pass.failures.append(LibraryCompletionFailure(trackIDs: ids.compactMap(UUID.init(uuidString:)), title: title, reason: reason))
    }

    private func note(_ title: String, _ detail: String, _ phase: LibraryCompletionPhase, _ index: Int, _ total: Int, _ track: EnrichmentTrack) {
        pass.events.append(LibraryCompletionProgressEvent(title: title, detail: detail))
        if pass.events.count > Self.shownEvents { pass.events.removeFirst() }
        report(phase, index, total, track, label: title, detail: detail)
    }

    private func report(_ phase: LibraryCompletionPhase, _ done: Int, _ total: Int, _ track: EnrichmentTrack? = nil, label: String? = nil, detail: String) {
        progress = LibraryCompletionProgress(
            phase: phase, processedCount: done, totalCount: total, currentTrackTitle: track?.title, currentArtist: track?.artist,
            currentAlbum: track?.album, currentTaskLabel: label, recentEvents: pass.events, detail: detail)
    }
}
