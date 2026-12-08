//
//  LibraryCompletionService.swift
//  myPlayer2
//
//  Manual library-wide metadata and lyrics completion.
//

import Foundation
import Observation

struct LibraryCompletionOptions: Equatable, Sendable {
    var fillMetadata = true
    var fillLyrics = true
    var fillMotionArtwork = true

    var hasSelection: Bool {
        fillMetadata || fillLyrics || fillMotionArtwork
    }
}

struct LibraryCompletionProgressEvent: Identifiable, Sendable {
    let id = UUID()
    let title: String
    let detail: String
}

enum LibraryCompletionPhase: String, Sendable {
    case idle
    case scanning
    case metadata
    case lyrics
    case motionArtwork
    case cancelled
    case completed

    var title: String {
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

struct LibraryCompletionProgress: Sendable {
    let phase: LibraryCompletionPhase
    let processedCount: Int
    let totalCount: Int
    let currentTrackTitle: String?
    let currentArtist: String?
    let currentAlbum: String?
    let currentTaskLabel: String?
    let recentEvents: [LibraryCompletionProgressEvent]
    let detail: String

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

    var fractionCompleted: Double {
        guard totalCount > 0 else { return 0 }
        return min(1, max(0, Double(processedCount) / Double(totalCount)))
    }
}

struct LibraryCompletionFailure: Identifiable, Sendable {
    let id = UUID()
    let trackIDs: [UUID]
    let title: String
    let reason: String
}

struct LibraryCompletionResult: Sendable {
    let processedTrackCount: Int
    let metadataItemsFilledCount: Int
    let lyricsFilledTrackCount: Int
    var motionArtworkAlbumCount = 0
    var motionArtworkTrackCount = 0
    let skippedExistingDataCount: Int
    let failureCount: Int
    let failures: [LibraryCompletionFailure]
    let updatedTrackIDs: [UUID]
    let cancelled: Bool
}

private enum LibraryCompletionCachedCover {
    case found(Data)
    case missing(String)
}

private struct TrackMetadataFieldSnapshot {
    let album: String
    let userDescription: String
    let genreTags: [String]
    let language: String
    let labelOrCompany: String
    let releaseDate: Date?
    let qqMusicSongMid: String?

    init(_ track: Track) {
        album = track.album
        userDescription = track.userDescription
        genreTags = track.genreTags
        language = track.language
        labelOrCompany = track.labelOrCompany
        releaseDate = track.releaseDate
        qqMusicSongMid = track.qqMusicSongMid
    }

    func filledFieldCount(comparedWith after: TrackMetadataFieldSnapshot) -> Int {
        var count = 0
        if MetadataDetailApplicator.shouldFillMissingAlbum(album),
           !MetadataDetailApplicator.shouldFillMissingAlbum(after.album) {
            count += 1
        }
        if Self.isBlank(userDescription), !Self.isBlank(after.userDescription) { count += 1 }
        if genreTags.isEmpty, !after.genreTags.isEmpty { count += 1 }
        if Self.isBlank(language), !Self.isBlank(after.language) { count += 1 }
        if Self.isBlank(labelOrCompany), !Self.isBlank(after.labelOrCompany) { count += 1 }
        if releaseDate == nil, after.releaseDate != nil { count += 1 }
        if Self.isBlank(qqMusicSongMid), !Self.isBlank(after.qqMusicSongMid) { count += 1 }
        return count
    }

    func existingFieldCount() -> Int {
        var count = 0
        if !MetadataDetailApplicator.shouldFillMissingAlbum(album) { count += 1 }
        if !Self.isBlank(userDescription) { count += 1 }
        if !genreTags.isEmpty { count += 1 }
        if !Self.isBlank(language) { count += 1 }
        if !Self.isBlank(labelOrCompany) { count += 1 }
        if releaseDate != nil { count += 1 }
        if !Self.isBlank(qqMusicSongMid) { count += 1 }
        return count
    }

    func hasMissingFields() -> Bool {
        MetadataDetailApplicator.shouldFillMissingAlbum(album)
            || Self.isBlank(userDescription)
            || genreTags.isEmpty
            || Self.isBlank(language)
            || Self.isBlank(labelOrCompany)
            || releaseDate == nil
            || Self.isBlank(qqMusicSongMid)
    }

    private static func isBlank(_ value: String?) -> Bool {
        value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true
    }
}

private struct ArtistMetadataFieldSnapshot {
    let description: String
    let genreTags: [String]
    let region: String
    let foreignName: String
    let qqMusicSingerMid: String?
    let hasArtwork: Bool

    init(_ entry: ArtistEntry) {
        description = entry.description
        genreTags = entry.genreTags
        region = entry.region
        foreignName = entry.foreignName
        qqMusicSingerMid = entry.qqMusicSingerMid
        hasArtwork = entry.hasArtwork
    }

    func existingFieldCount() -> Int {
        var count = 0
        if !Self.isBlank(description) { count += 1 }
        if !genreTags.isEmpty { count += 1 }
        if !Self.isBlank(region) { count += 1 }
        if !Self.isBlank(foreignName) { count += 1 }
        if !Self.isBlank(qqMusicSingerMid) { count += 1 }
        if hasArtwork { count += 1 }
        return count
    }

    func metadataMissingCount() -> Int {
        var count = 0
        if Self.isBlank(description) { count += 1 }
        if genreTags.isEmpty { count += 1 }
        if Self.isBlank(region) { count += 1 }
        if Self.isBlank(foreignName) { count += 1 }
        if Self.isBlank(qqMusicSingerMid) { count += 1 }
        return count
    }

    func filledMetadataCount(comparedWith after: ArtistMetadataFieldSnapshot) -> Int {
        var count = 0
        if Self.isBlank(description), !Self.isBlank(after.description) { count += 1 }
        if genreTags.isEmpty, !after.genreTags.isEmpty { count += 1 }
        if Self.isBlank(region), !Self.isBlank(after.region) { count += 1 }
        if Self.isBlank(foreignName), !Self.isBlank(after.foreignName) { count += 1 }
        if Self.isBlank(qqMusicSingerMid), !Self.isBlank(after.qqMusicSingerMid) { count += 1 }
        return count
    }

    private static func isBlank(_ value: String?) -> Bool {
        value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true
    }
}

private struct AlbumMetadataFieldSnapshot {
    let description: String
    let hasYear: Bool
    let albumType: String
    let genreTags: [String]
    let language: String
    let labelOrCompany: String
    let qqMusicAlbumMid: String?
    let hasArtwork: Bool

    init(_ entry: AlbumEntry) {
        description = entry.description
        hasYear = entry.year != nil || entry.releaseYear != nil || entry.releaseDate != nil
        albumType = entry.albumType
        genreTags = entry.genreTags
        language = entry.language
        labelOrCompany = entry.labelOrCompany
        qqMusicAlbumMid = entry.qqMusicAlbumMid
        hasArtwork = entry.hasArtwork
    }

    func existingFieldCount() -> Int {
        var count = 0
        if !Self.isBlank(description) { count += 1 }
        if hasYear { count += 1 }
        if !Self.isBlank(albumType) { count += 1 }
        if !genreTags.isEmpty { count += 1 }
        if !Self.isBlank(language) { count += 1 }
        if !Self.isBlank(labelOrCompany) { count += 1 }
        if !Self.isBlank(qqMusicAlbumMid) { count += 1 }
        if hasArtwork { count += 1 }
        return count
    }

    func metadataMissingCount() -> Int {
        var count = 0
        if Self.isBlank(description) { count += 1 }
        if !hasYear { count += 1 }
        if Self.isBlank(albumType) { count += 1 }
        if genreTags.isEmpty { count += 1 }
        if Self.isBlank(language) { count += 1 }
        if Self.isBlank(labelOrCompany) { count += 1 }
        if Self.isBlank(qqMusicAlbumMid) { count += 1 }
        return count
    }

    func filledMetadataCount(comparedWith after: AlbumMetadataFieldSnapshot) -> Int {
        var count = 0
        if Self.isBlank(description), !Self.isBlank(after.description) { count += 1 }
        if !hasYear, after.hasYear { count += 1 }
        if Self.isBlank(albumType), !Self.isBlank(after.albumType) { count += 1 }
        if genreTags.isEmpty, !after.genreTags.isEmpty { count += 1 }
        if Self.isBlank(language), !Self.isBlank(after.language) { count += 1 }
        if Self.isBlank(labelOrCompany), !Self.isBlank(after.labelOrCompany) { count += 1 }
        if Self.isBlank(qqMusicAlbumMid), !Self.isBlank(after.qqMusicAlbumMid) { count += 1 }
        return count
    }

    private static func isBlank(_ value: String?) -> Bool {
        value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true
    }
}

@MainActor
@Observable
final class LibraryCompletionService {
    private static let maxProgressEventCount = 4
    private static let maxTrackCoverCacheEntryCount = 32
    private static let maxTrackCoverCacheBytes = 16 * 1_024 * 1_024

    enum Stage: Equatable {
        case selection
        case running
        case result
    }

    private(set) var stage: Stage = .selection
    private(set) var options = LibraryCompletionOptions()
    private(set) var progress: LibraryCompletionProgress = .idle
    private(set) var result: LibraryCompletionResult?
    private(set) var isStopping = false
    private(set) var showsInSidebar = false
    private(set) var isClosed = false

    @ObservationIgnored private let libraryVM: LibraryViewModel
    @ObservationIgnored private let importEnrichmentService: ImportEnrichmentService
    @ObservationIgnored private let qqMusicCoverService: QQMusicCoverService
    @ObservationIgnored private let lyricsSearchCoordinator: LyricsSearchCoordinator
    @ObservationIgnored private let amllDBService: AMLLDBService
    @ObservationIgnored private let musicEnrichmentService: MusicEnrichmentService?
    @ObservationIgnored private var processedArtistKeys: Set<String> = []
    @ObservationIgnored private var processedAlbumKeys: Set<String> = []
    @ObservationIgnored private var artistEntryCache: [String: ArtistEntry] = [:]
    @ObservationIgnored private var albumEntryCache: [String: AlbumEntry] = [:]
    @ObservationIgnored private var trackCoverCache: [String: LibraryCompletionCachedCover] = [:]
    @ObservationIgnored private var trackCoverCacheBytes = 0
    @ObservationIgnored private var progressEvents: [LibraryCompletionProgressEvent] = []
    @ObservationIgnored private var task: Task<Void, Never>?

    func start(options: LibraryCompletionOptions) {
        guard !isClosed, stage == .selection, options.hasSelection else { return }
        self.options = options
        progress = LibraryCompletionProgress(
            phase: .scanning,
            processedCount: 0,
            totalCount: 0,
            currentTrackTitle: nil,
            detail: "正在扫描本地曲库"
        )
        stage = .running
        task = Task(priority: .utility) { [weak self] in
            guard let self, !self.isClosed else { return }
            let result = await self.completeLibrary(options: options)
            self.task = nil
            guard !self.isClosed else { return }
            self.result = result
            self.isStopping = false
            self.stage = .result
        }
    }

    func continueInBackground() {
        guard !isClosed, stage != .selection else { return }
        showsInSidebar = true
    }

    /// Stop scheduling work and let the current lookup save its results.
    func requestStop() {
        guard !isClosed, stage == .running else { return }
        isStopping = true
    }

    func dismissResult() {
        guard stage == .result else { return }
        showsInSidebar = false
        result = nil
        progress = .idle
        stage = .selection
    }

    /// A library switch must drain this job before releasing its repository.
    func quiesce() async {
        isClosed = true
        showsInSidebar = false
        task?.cancel()
        await task?.value
        task = nil
        isStopping = false
        result = nil
        progress = .idle
        stage = .selection
    }

    private var shouldStop: Bool { isStopping || Task.isCancelled }

    init(
        libraryVM: LibraryViewModel,
        importEnrichmentService: ImportEnrichmentService,
        qqMusicCoverService: QQMusicCoverService,
        lyricsSearchCoordinator: LyricsSearchCoordinator,
        amllDBService: AMLLDBService,
        musicEnrichmentService: MusicEnrichmentService? = nil
    ) {
        self.libraryVM = libraryVM
        self.importEnrichmentService = importEnrichmentService
        self.qqMusicCoverService = qqMusicCoverService
        self.lyricsSearchCoordinator = lyricsSearchCoordinator
        self.amllDBService = amllDBService
        self.musicEnrichmentService = musicEnrichmentService
    }

    private func completeLibrary(options: LibraryCompletionOptions) async -> LibraryCompletionResult {
        clearCompletionCaches()
        defer { clearCompletionCaches() }
        artistEntryCache = Dictionary(uniqueKeysWithValues: libraryVM.artistEntries.map { ($0.canonicalName, $0) })
        albumEntryCache = Dictionary(uniqueKeysWithValues: libraryVM.albumEntries.map { ($0.canonicalKey, $0) })

        let tracks = libraryVM.allTracks.sorted {
            if $0.title.localizedStandardCompare($1.title) == .orderedSame {
                return $0.id.uuidString < $1.id.uuidString
            }
            return $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }

        var metadataItemsFilledCount = 0
        var lyricsFilledTrackCount = 0
        var skippedExistingDataCount = 0
        var failures: [LibraryCompletionFailure] = []
        var updatedTrackIDs: Set<UUID> = []
        var processedTrackCount = 0
        var motion = EnrichmentOutcome()

        report(
            LibraryCompletionProgress(
                phase: .scanning,
                processedCount: 0,
                totalCount: tracks.count,
                currentTrackTitle: nil,
                currentArtist: nil,
                currentAlbum: nil,
                currentTaskLabel: nil,
                detail: "已读取本地曲库，共 \(tracks.count) 首"
            )
        )

        // Song information and lyrics come from per-song searches; motion
        // artwork alone needs no pass over every song.
        for (index, track) in tracks.enumerated() where options.fillMetadata || options.fillLyrics {
            if index.isMultiple(of: 32) { await Task.yield() }
            if shouldStop { break }

            await waitForImportedTrack(track, at: index, total: tracks.count, options: options)
            if shouldStop { break }
            guard let currentTrack = libraryVM.visibleTrack(id: track.id) else { continue }
            var trackUpdated = false

            if options.fillMetadata {
                report(
                    LibraryCompletionProgress(
                        phase: .metadata,
                        processedCount: index,
                        totalCount: tracks.count,
                        currentTrackTitle: currentTrack.title,
                        currentArtist: currentTrack.artist,
                        currentAlbum: currentTrack.album,
                        currentTaskLabel: "歌曲信息",
                        detail: "正在检查歌曲信息"
                    )
                )
                let outcome = await completeMetadata(
                    for: currentTrack,
                    index: index,
                    totalCount: tracks.count
                )
                metadataItemsFilledCount += outcome.filledCount
                skippedExistingDataCount += outcome.skippedExistingCount
                failures.append(contentsOf: outcome.failures)
                trackUpdated = trackUpdated || outcome.trackUpdated
            }

            if options.fillLyrics, !shouldStop, let lyricsTrack = libraryVM.visibleTrack(id: track.id) {
                report(
                    LibraryCompletionProgress(
                        phase: .lyrics,
                        processedCount: index,
                        totalCount: tracks.count,
                        currentTrackTitle: lyricsTrack.title,
                        currentArtist: lyricsTrack.artist,
                        currentAlbum: lyricsTrack.album,
                        currentTaskLabel: "歌词",
                        detail: "正在检查歌词"
                    )
                )
                let outcome = await completeLyrics(
                    for: lyricsTrack,
                    index: index,
                    totalCount: tracks.count
                )
                lyricsFilledTrackCount += outcome.filled ? 1 : 0
                skippedExistingDataCount += outcome.skippedExisting ? 1 : 0
                failures.append(contentsOf: outcome.failure.map { [$0] } ?? [])
                trackUpdated = trackUpdated || outcome.filled
            }

            if trackUpdated {
                updatedTrackIDs.insert(currentTrack.id)
            }
            processedTrackCount += 1

            report(
                LibraryCompletionProgress(
                    phase: options.fillLyrics ? .lyrics : .metadata,
                    processedCount: index + 1,
                    totalCount: tracks.count,
                    currentTrackTitle: currentTrack.title,
                    currentArtist: currentTrack.artist,
                    currentAlbum: currentTrack.album,
                    currentTaskLabel: nil,
                    detail: "已处理 \(index + 1) / \(tracks.count)"
                )
            )
        }

        if !(options.fillMetadata || options.fillLyrics) { processedTrackCount = tracks.count }
        if let musicEnrichmentService, options.fillMetadata || options.fillMotionArtwork, !shouldStop {
            motion = await completeEnrichment(
                tracks: tracks.compactMap { libraryVM.visibleTrack(id: $0.id) },
                options: options, service: musicEnrichmentService
            )
            updatedTrackIDs.formUnion(motion.filledTrackIDs)
            failures.append(contentsOf: motion.failures)
        }

        // Whatever was found before a stop is already saved; show it.
        if !updatedTrackIDs.isEmpty {
            libraryVM.notifyTrackAuxiliaryDataChanged(trackIDs: Array(updatedTrackIDs))
        }
        await libraryVM.finishRepositoryTrackUpdates()

        let stopped = shouldStop
        if stopped {
            reportCancelled(processedCount: processedTrackCount, totalCount: tracks.count)
        } else {
            report(
                LibraryCompletionProgress(
                    phase: .completed,
                    processedCount: tracks.count,
                    totalCount: tracks.count,
                    currentTrackTitle: nil,
                    currentArtist: nil,
                    currentAlbum: nil,
                    currentTaskLabel: nil,
                    detail: "全库补全任务完成"
                )
            )
        }

        var result = makeResult(
            processedTrackCount: processedTrackCount,
            metadataItemsFilledCount: metadataItemsFilledCount,
            lyricsFilledTrackCount: lyricsFilledTrackCount,
            skippedExistingDataCount: skippedExistingDataCount,
            failures: failures,
            updatedTrackIDs: updatedTrackIDs,
            cancelled: stopped
        )
        result.motionArtworkAlbumCount = motion.motionAlbumCount
        result.motionArtworkTrackCount = motion.motionTrackCount
        return result
    }

    private func waitForImportedTrack(
        _ track: Track, at index: Int, total: Int, options: LibraryCompletionOptions
    ) async {
        let hasOutstandingImportWork = {
            self.importEnrichmentService.hasOutstandingWork(
                for: track.id, includingLyrics: options.fillLyrics, includingMetadata: options.fillMetadata
            )
        }
        guard hasOutstandingImportWork() else { return }
        reportTrackProgress(
            phase: options.fillMetadata ? .metadata : .lyrics,
            index: index, totalCount: total, track: track, taskLabel: "等待导入补全"
        )
        // The import queue owns its lookups through the sidecar flush. Read
        // the updated library snapshot before trying any remaining fields.
        repeat {
            try? await Task.sleep(for: .milliseconds(200))
            guard !shouldStop else { return }
        } while hasOutstandingImportWork()
        await libraryVM.finishRepositoryTrackUpdates()
    }

    private struct MetadataOutcome {
        var filledCount = 0
        var skippedExistingCount = 0
        var failures: [LibraryCompletionFailure] = []
        var trackUpdated = false
    }

    private struct LyricsOutcome {
        var filled = false
        var skippedExisting = false
        var failure: LibraryCompletionFailure?
    }

    private struct EnrichmentOutcome {
        var filledTrackIDs: Set<UUID> = []
        var failures: [LibraryCompletionFailure] = []
        var motionAlbumCount = 0
        var motionTrackCount = 0
    }

    /// One song, or one album for motion artwork.
    nonisolated private struct EnrichmentItem: Sendable {
        var trackIDs: [UUID]
        var queries: [MusicEnrichmentQuery]
        var title: String
        var artist: String
        var album: String
    }

    /// A pass the user started runs several items at once; the idle queue stays serial.
    private static let parallelLimit = 4

    /// Catalog details for every song, then motion artwork once per album.
    private func completeEnrichment(
        tracks: [Track],
        options: LibraryCompletionOptions,
        service: MusicEnrichmentService
    ) async -> EnrichmentOutcome {
        var outcome = EnrichmentOutcome()
        let motionBefore = Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, $0.motionArtwork) })
        if options.fillMetadata {
            let items = tracks.map { track in
                EnrichmentItem(trackIDs: [track.id], queries: [MusicEnrichmentWorkSource.query(track)],
                    title: track.title, artist: track.artist, album: track.album)
            }
            outcome.failures += await runParallel(items, phase: .metadata, label: "歌曲资料") { item in
                _ = try await service.completeIndependently(query: item.queries[0], includeMotion: false)
            }
        }
        if options.fillMotionArtwork, !shouldStop {
            var order: [String] = []
            var albums: [String: [Track]] = [:]
            for track in tracks {
                let key = MusicEnrichmentWorkSource.albumKey(track) ?? "track:\(track.id.uuidString)"
                if albums[key] == nil { order.append(key) }
                albums[key, default: []].append(track)
            }
            let items = order.compactMap { albums[$0] }.compactMap { songs -> EnrichmentItem? in
                guard let first = songs.first else { return nil }
                return EnrichmentItem(trackIDs: songs.map(\.id), queries: songs.map(MusicEnrichmentWorkSource.query),
                    title: first.album.isEmpty ? first.title : first.album, artist: first.albumArtist ?? first.artist, album: first.album)
            }
            outcome.failures += await runParallel(items, phase: .motionArtwork, label: "动态封面") { item in
                _ = try await service.completeAlbumMotion(queries: item.queries)
            }
        }
        let current = Dictionary(libraryVM.allTracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let changed = tracks.compactMap { current[$0.id] }.filter { $0.motionArtwork != motionBefore[$0.id] ?? nil }
        let gained = changed.filter { $0.motionArtwork != nil && motionBefore[$0.id] ?? nil == nil }
        outcome.filledTrackIDs = Set(changed.map(\.id))
        outcome.motionTrackCount = gained.count
        outcome.motionAlbumCount = Set(gained.map { MusicEnrichmentWorkSource.albumKey($0) ?? $0.id.uuidString }).count
        return outcome
    }

    private func runParallel(
        _ items: [EnrichmentItem],
        phase: LibraryCompletionPhase,
        label: String,
        work: @escaping @Sendable @MainActor (EnrichmentItem) async throws -> Void
    ) async -> [LibraryCompletionFailure] {
        var failures: [LibraryCompletionFailure] = []
        var finished = 0
        await withTaskGroup(of: (EnrichmentItem, String?).self) { group in
            var pending = items.makeIterator()
            for _ in 0..<Self.parallelLimit {
                guard !shouldStop, let item = pending.next() else { break }
                group.addTask { await Self.attempt(item, label: label, work) }
            }
            for await (item, error) in group {
                finished += 1
                if let error {
                    failures.append(LibraryCompletionFailure(trackIDs: item.trackIDs, title: item.title, reason: error))
                }
                report(LibraryCompletionProgress(
                    phase: phase, processedCount: finished, totalCount: items.count,
                    currentTrackTitle: item.title, currentArtist: item.artist, currentAlbum: item.album,
                    currentTaskLabel: label, detail: "已处理 \(finished) / \(items.count)"
                ))
                if !shouldStop, let next = pending.next() {
                    group.addTask { await Self.attempt(next, label: label, work) }
                }
            }
        }
        return failures
    }

    /// Nothing found is not a failure; only trouble the user can act on is listed.
    private static func attempt(
        _ item: EnrichmentItem, label: String, _ work: @Sendable @MainActor (EnrichmentItem) async throws -> Void
    ) async -> (EnrichmentItem, String?) {
        do {
            try await work(item)
            return (item, nil)
        } catch is CancellationError {
            return (item, nil)
        } catch {
            return (item, MusicEnrichmentHelperError.isRetryable(error) ? "\(label)联网失败，稍后再试" : "暂未补全\(label)")
        }
    }

    private func metadataEventDetail(filledCount: Int) -> String {
        filledCount > 0 ? "补全 \(filledCount) 项内容" : "已找到可用内容"
    }

    private func completeMetadata(
        for track: Track,
        index: Int,
        totalCount: Int
    ) async -> MetadataOutcome {
        var outcome = MetadataOutcome()
        let artworkAlreadyPresent = await trackHasArtwork(track)
        let beforeTrack = TrackMetadataFieldSnapshot(track)
        outcome.skippedExistingCount += beforeTrack.existingFieldCount()
        if artworkAlreadyPresent {
            outcome.skippedExistingCount += 1
        }

        if beforeTrack.hasMissingFields() {
            let query = lookupQuery(for: track)
            switch await MetadataEnrichmentWorker.fetchTrackMetadata(
                title: query.title,
                artist: query.artist,
                album: query.album,
                duration: query.duration > 0 ? query.duration : nil
            ) {
            case .completed(let detail):
                var filled = 0
                let write = await libraryVM.applyLibraryCompletionEdit(
                    trackID: track.id, mode: .metaOnly, reason: "manualLibraryCompletionMetadata"
                ) { current in
                    guard self.canApplyLookup(query, to: current) else { return false }
                    let before = TrackMetadataFieldSnapshot(current)
                    guard MetadataDetailCoordinator.shared.applyMissingFields(detail, to: current) else { return false }
                    filled = before.filledFieldCount(comparedWith: TrackMetadataFieldSnapshot(current))
                    return true
                }
                switch write {
                case .saved:
                    outcome.filledCount += filled
                    outcome.trackUpdated = true
                    recordProgressEvent(
                        title: "歌曲信息",
                        detail: metadataEventDetail(filledCount: filled),
                        phase: .metadata,
                        index: index,
                        totalCount: totalCount,
                        track: track,
                        taskLabel: "歌曲信息"
                    )
                case .failed:
                    outcome.failures.append(failure(track: track, reason: "歌曲信息保存失败"))
                case .unchanged:
                    break
                }
            case .noResults:
                outcome.failures.append(failure(track: track, reason: "暂未找到歌曲信息"))
            case .failed(_):
                outcome.failures.append(failure(track: track, reason: "暂未补全歌曲信息"))
            }
        }

        guard !shouldStop, let track = libraryVM.visibleTrack(id: track.id) else { return outcome }
        if !artworkAlreadyPresent && !track.hasArtwork && track.artworkIsUserSelected != true {
            reportTrackProgress(
                phase: .metadata,
                index: index,
                totalCount: totalCount,
                track: track,
                taskLabel: "封面"
            )
            let query = lookupQuery(for: track)
            switch await coverData(for: track) {
            case .found(let data):
                let write = await libraryVM.applyLibraryCompletionEdit(
                    trackID: track.id, mode: .metaAndArtwork, reason: "manualLibraryCompletionArtwork"
                ) { current in
                    guard self.canApplyLookup(query, to: current),
                          current.artworkIsUserSelected != true, !current.hasArtwork else { return false }
                    current.artworkData = data
                    current.artworkIsUserSelected = false
                    return true
                }
                switch write {
                case .saved:
                    outcome.filledCount += 1
                    outcome.trackUpdated = true
                    recordProgressEvent(
                        title: "封面",
                        detail: "已找到歌曲封面",
                        phase: .metadata,
                        index: index,
                        totalCount: totalCount,
                        track: track,
                        taskLabel: "封面"
                    )
                case .unchanged:
                    outcome.skippedExistingCount += 1
                case .failed:
                    outcome.failures.append(failure(track: track, reason: "封面保存失败"))
                }
            case .missing(let reason):
                outcome.failures.append(failure(track: track, reason: reason))
            }
        }

        guard !shouldStop else { return outcome }
        let artistResult = await completeArtistMetadataIfNeeded(
            for: track,
            index: index,
            totalCount: totalCount
        )
        outcome.filledCount += artistResult.filledCount
        outcome.skippedExistingCount += artistResult.skippedExistingCount
        outcome.failures.append(contentsOf: artistResult.failures)

        guard !shouldStop else { return outcome }
        let albumResult = await completeAlbumMetadataIfNeeded(
            for: track,
            index: index,
            totalCount: totalCount
        )
        outcome.filledCount += albumResult.filledCount
        outcome.skippedExistingCount += albumResult.skippedExistingCount
        outcome.failures.append(contentsOf: albumResult.failures)

        return outcome
    }

    private func completeLyrics(
        for track: Track,
        index: Int,
        totalCount: Int
    ) async -> LyricsOutcome {
        if !track.allowsAutomaticLyrics || trackHasLyrics(track) {
            return LyricsOutcome(filled: false, skippedExisting: true, failure: nil)
        }

        let query = lookupQuery(for: track)
        switch await ImportEnrichmentWorker.fetchLyrics(
            title: query.title,
            artist: query.artist,
            album: query.album,
            duration: query.duration > 0 ? query.duration : nil,
            lyricsSearchCoordinator: lyricsSearchCoordinator,
            amllDBService: amllDBService
        ) {
        case .completed(let ttml):
            let write = await libraryVM.applyLibraryCompletionEdit(
                trackID: track.id, mode: .metaAndLyrics, reason: "manualLibraryCompletionLyrics"
            ) { current in
                guard self.canApplyLookup(query, to: current),
                      current.allowsAutomaticLyrics, !self.trackHasLyrics(current) else { return false }
                current.ttmlLyricText = ttml
                return true
            }
            switch write {
            case .saved:
                recordProgressEvent(
                    title: "歌词",
                    detail: "已找到歌词",
                    phase: .lyrics,
                    index: index,
                    totalCount: totalCount,
                    track: track,
                    taskLabel: "歌词"
                )
                return LyricsOutcome(filled: true, skippedExisting: false, failure: nil)
            case .unchanged:
                return LyricsOutcome(filled: false, skippedExisting: true, failure: nil)
            case .failed:
                return LyricsOutcome(failure: failure(track: track, reason: "歌词保存失败"))
            }
        case .noResults:
            return LyricsOutcome(filled: false, skippedExisting: false, failure: failure(track: track, reason: "暂未找到歌词"))
        case .failed(_):
            return LyricsOutcome(filled: false, skippedExisting: false, failure: failure(track: track, reason: "暂未补全歌词"))
        }
    }

    private func completeArtistMetadataIfNeeded(
        for track: Track,
        index: Int,
        totalCount: Int
    ) async -> MetadataOutcome {
        var outcome = MetadataOutcome()
        let canonical = LibraryNormalization.normalizeArtist(track.artist)
        guard canonical != LibraryNormalization.normalizeArtist(nil),
              !processedArtistKeys.contains(canonical)
        else { return outcome }
        processedArtistKeys.insert(canonical)

        var entry = artistEntry(for: track.artist)
        let before = ArtistMetadataFieldSnapshot(entry)
        outcome.skippedExistingCount += before.existingFieldCount()

        if before.metadataMissingCount() > 0 {
            reportTrackProgress(
                phase: .metadata,
                index: index,
                totalCount: totalCount,
                track: track,
                taskLabel: "艺人"
            )
            switch await MetadataEnrichmentWorker.fetchArtistMetadata(name: entry.displayName) {
            case .completed(let detail):
                guard !Task.isCancelled else { return outcome }
                entry = libraryVM.artistEntries.first { $0.canonicalName == canonical } ?? entry
                let result = MetadataDetailCoordinator.shared.applyMissingFields(detail, to: entry)
                if result.changed {
                    let filled = before.filledMetadataCount(comparedWith: ArtistMetadataFieldSnapshot(result.value))
                    entry = result.value
                    artistEntryCache[canonical] = entry
                    outcome.filledCount += filled
                    await libraryVM.saveArtistEntry(entry)
                    recordProgressEvent(
                        title: "艺人",
                        detail: "\(entry.displayName)  \(metadataEventDetail(filledCount: filled))",
                        phase: .metadata,
                        index: index,
                        totalCount: totalCount,
                        track: track,
                        taskLabel: "艺人"
                    )
                }
            case .noResults:
                outcome.failures.append(failure(track: track, reason: "暂未找到艺人信息：\(entry.displayName)"))
            case .failed(_):
                outcome.failures.append(failure(track: track, reason: "暂未补全艺人信息：\(entry.displayName)"))
            }
        }

        if !shouldStop && !ArtistMetadataFieldSnapshot(entry).hasArtwork {
            reportTrackProgress(
                phase: .metadata,
                index: index,
                totalCount: totalCount,
                track: track,
                taskLabel: "艺人封面"
            )
            let changed = await libraryVM.autofillArtistArtworkIfMissing(entry)
            if changed {
                outcome.filledCount += 1
                recordProgressEvent(
                    title: "艺人封面",
                    detail: entry.displayName,
                    phase: .metadata,
                    index: index,
                    totalCount: totalCount,
                    track: track,
                    taskLabel: "艺人封面"
                )
            } else {
                outcome.failures.append(failure(track: track, reason: "暂未找到艺人封面：\(entry.displayName)"))
            }
        }

        return outcome
    }

    private func completeAlbumMetadataIfNeeded(
        for track: Track,
        index: Int,
        totalCount: Int
    ) async -> MetadataOutcome {
        var outcome = MetadataOutcome()
        guard !LibraryNormalization.isUnknownAlbum(track.album) else { return outcome }
        let key = LibraryNormalization.normalizedAlbumKey(album: track.album)
        guard !processedAlbumKeys.contains(key) else { return outcome }
        processedAlbumKeys.insert(key)

        var entry = albumEntry(for: track)
        let before = AlbumMetadataFieldSnapshot(entry)
        outcome.skippedExistingCount += before.existingFieldCount()

        if before.metadataMissingCount() > 0 {
            reportTrackProgress(
                phase: .metadata,
                index: index,
                totalCount: totalCount,
                track: track,
                taskLabel: "专辑"
            )
            switch await MetadataEnrichmentWorker.fetchAlbumMetadata(album: entry.displayTitle, artist: entry.primaryArtistDisplayName) {
            case .completed(let detail):
                guard !Task.isCancelled else { return outcome }
                entry = libraryVM.albumEntries.first { $0.canonicalKey == key } ?? entry
                let result = MetadataDetailCoordinator.shared.applyMissingFields(detail, to: entry)
                if result.changed {
                    let filled = before.filledMetadataCount(comparedWith: AlbumMetadataFieldSnapshot(result.value))
                    entry = result.value
                    albumEntryCache[key] = entry
                    outcome.filledCount += filled
                    await libraryVM.saveAlbumEntry(entry)
                    recordProgressEvent(
                        title: "专辑",
                        detail: "\(entry.displayTitle)  \(metadataEventDetail(filledCount: filled))",
                        phase: .metadata,
                        index: index,
                        totalCount: totalCount,
                        track: track,
                        taskLabel: "专辑"
                    )
                }
            case .noResults:
                outcome.failures.append(failure(track: track, reason: "暂未找到专辑信息：\(entry.displayTitle)"))
            case .failed(_):
                outcome.failures.append(failure(track: track, reason: "暂未补全专辑信息：\(entry.displayTitle)"))
            }
        }

        if !shouldStop && !AlbumMetadataFieldSnapshot(entry).hasArtwork {
            reportTrackProgress(
                phase: .metadata,
                index: index,
                totalCount: totalCount,
                track: track,
                taskLabel: "专辑封面"
            )
            switch await MetadataEnrichmentWorker.fetchAlbumArtwork(
                album: entry.displayTitle,
                artist: entry.primaryArtistDisplayName,
                qqMusicCoverService: qqMusicCoverService
            ) {
            case .completed(let data):
                guard !Task.isCancelled else { return outcome }
                var latest = libraryVM.albumEntries.first { $0.canonicalKey == key } ?? entry
                if !latest.hasArtwork {
                    latest.artworkData = data
                    latest.artworkFileName = "artwork.png"
                    latest.updatedAt = Date()
                    albumEntryCache[key] = latest
                    outcome.filledCount += 1
                    await libraryVM.saveAlbumEntry(latest)
                    recordProgressEvent(
                        title: "专辑封面",
                        detail: latest.displayTitle,
                        phase: .metadata,
                        index: index,
                        totalCount: totalCount,
                        track: track,
                        taskLabel: "专辑封面"
                    )
                } else {
                    outcome.skippedExistingCount += 1
                }
            case .noResults:
                outcome.failures.append(failure(track: track, reason: "暂未找到专辑封面：\(entry.displayTitle)"))
            case .failed(_):
                outcome.failures.append(failure(track: track, reason: "暂未补全专辑封面：\(entry.displayTitle)"))
            }
        }

        return outcome
    }

    private func coverData(for track: Track) async -> LibraryCompletionCachedCover {
        let key = trackCoverCacheKey(for: track)
        if let cached = trackCoverCache[key] {
            return cached
        }

        let result: LibraryCompletionCachedCover
        switch await ImportEnrichmentWorker.fetchCover(
            title: track.title,
            artist: track.artist,
            album: track.album,
            duration: track.duration > 0 ? track.duration : nil,
            qqMusicCoverService: qqMusicCoverService
        ) {
        case .completed(let data):
            result = .found(data)
        case .noResults:
            result = .missing("暂未找到歌曲封面")
        case .failed(_):
            result = .missing("暂未补全歌曲封面")
        }
        storeTrackCoverResult(result, for: key)
        return result
    }

    private func storeTrackCoverResult(_ result: LibraryCompletionCachedCover, for key: String) {
        let resultBytes: Int
        switch result {
        case .found(let data):
            resultBytes = data.count
        case .missing:
            resultBytes = 0
        }

        guard resultBytes <= Self.maxTrackCoverCacheBytes else {
            if let previous = trackCoverCache.removeValue(forKey: key),
               case .found(let data) = previous {
                trackCoverCacheBytes -= data.count
            }
            return
        }

        if let previous = trackCoverCache.updateValue(result, forKey: key),
           case .found(let data) = previous {
            trackCoverCacheBytes -= data.count
        }
        trackCoverCacheBytes += resultBytes

        while trackCoverCache.count > Self.maxTrackCoverCacheEntryCount
            || trackCoverCacheBytes > Self.maxTrackCoverCacheBytes {
            guard let evictedKey = trackCoverCache.keys.first(where: { $0 != key }),
                  let evicted = trackCoverCache.removeValue(forKey: evictedKey)
            else {
                trackCoverCache.removeValue(forKey: key)
                trackCoverCacheBytes -= resultBytes
                return
            }
            if case .found(let data) = evicted {
                trackCoverCacheBytes -= data.count
            }
        }
    }

    private func clearCompletionCaches() {
        processedArtistKeys.removeAll(keepingCapacity: false)
        processedAlbumKeys.removeAll(keepingCapacity: false)
        artistEntryCache.removeAll(keepingCapacity: false)
        albumEntryCache.removeAll(keepingCapacity: false)
        trackCoverCache.removeAll(keepingCapacity: false)
        trackCoverCacheBytes = 0
        progressEvents.removeAll(keepingCapacity: false)
    }

    private func trackCoverCacheKey(for track: Track) -> String {
        let albumKey = LibraryNormalization.normalizedAlbumKey(album: track.album)
        if !LibraryNormalization.isUnknownAlbum(track.album) {
            return "album:\(LibraryNormalization.normalizeArtist(track.artist)):\(albumKey)"
        }
        return "track:\(track.id.uuidString)"
    }

    private func artistEntry(for artist: String) -> ArtistEntry {
        let canonical = LibraryNormalization.normalizeArtist(artist)
        if let cached = artistEntryCache[canonical] {
            return cached
        }
        let now = Date()
        let entry = ArtistEntry(
            id: UUID(),
            canonicalName: canonical,
            displayName: LibraryNormalization.displayArtist(artist),
            createdAt: now,
            updatedAt: now,
            trackCount: 0,
            albumCount: 0,
            totalDuration: 0,
            isOrphaned: false
        )
        artistEntryCache[canonical] = entry
        return entry
    }

    private func albumEntry(for track: Track) -> AlbumEntry {
        let key = LibraryNormalization.normalizedAlbumKey(album: track.album)
        if let cached = albumEntryCache[key] {
            return cached
        }
        let now = Date()
        let entry = AlbumEntry(
            id: UUID(),
            canonicalKey: key,
            displayTitle: LibraryNormalization.displayAlbum(track.album),
            primaryArtistCanonicalName: LibraryNormalization.normalizeArtist(track.artist),
            primaryArtistDisplayName: LibraryNormalization.displayArtist(track.artist),
            createdAt: now,
            updatedAt: now,
            trackCount: 0,
            totalDuration: 0,
            isOrphaned: false
        )
        albumEntryCache[key] = entry
        return entry
    }

    private func trackHasArtwork(_ track: Track) async -> Bool {
        if let data = track.artworkData, !data.isEmpty {
            return true
        }
        if track.existingArtworkURL() != nil {
            return true
        }
        return await track.loadArtworkDataOffMainIfNeeded()?.isEmpty == false
    }

    private func trackHasLyrics(_ track: Track) -> Bool {
        LyricsFormatSupport.normalizedTTMLText(track.ttmlLyricText) != nil
            || [track.ttmlLyricsFileName, track.lyricsFileName, track.lyricsText].contains {
                $0?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            }
    }

    private func lookupQuery(for track: Track) -> MusicEnrichmentQuery {
        var query = MusicEnrichmentWorkSource.query(track)
        query.storedMotionArtwork = nil
        return query
    }

    private func canApplyLookup(_ query: MusicEnrichmentQuery, to track: Track) -> Bool {
        !isClosed && lookupQuery(for: track) == query
    }

    private func failure(track: Track, reason: String) -> LibraryCompletionFailure {
        LibraryCompletionFailure(trackIDs: [track.id], title: track.title, reason: reason)
    }

    private func report(_ newProgress: LibraryCompletionProgress) {
        progress = LibraryCompletionProgress(
            phase: newProgress.phase,
            processedCount: newProgress.processedCount,
            totalCount: newProgress.totalCount,
            currentTrackTitle: newProgress.currentTrackTitle,
            currentArtist: newProgress.currentArtist,
            currentAlbum: newProgress.currentAlbum,
            currentTaskLabel: newProgress.currentTaskLabel,
            recentEvents: newProgress.recentEvents.isEmpty ? progressEvents : newProgress.recentEvents,
            detail: newProgress.detail
        )
    }

    private func recordProgressEvent(
        title: String,
        detail: String,
        phase: LibraryCompletionPhase,
        index: Int,
        totalCount: Int,
        track: Track,
        taskLabel: String
    ) {
        progressEvents.append(
            LibraryCompletionProgressEvent(title: title, detail: detail)
        )
        if progressEvents.count > Self.maxProgressEventCount {
            progressEvents.removeFirst(progressEvents.count - Self.maxProgressEventCount)
        }
        report(
            LibraryCompletionProgress(
                phase: phase,
                processedCount: index,
                totalCount: totalCount,
                currentTrackTitle: track.title,
                currentArtist: track.artist,
                currentAlbum: track.album,
                currentTaskLabel: taskLabel,
                recentEvents: progressEvents,
                detail: detail
            )
        )
    }

    private func reportTrackProgress(
        phase: LibraryCompletionPhase,
        index: Int,
        totalCount: Int,
        track: Track,
        taskLabel: String
    ) {
        report(
            LibraryCompletionProgress(
                phase: phase,
                processedCount: index,
                totalCount: totalCount,
                currentTrackTitle: track.title,
                currentArtist: track.artist,
                currentAlbum: track.album,
                currentTaskLabel: taskLabel,
                recentEvents: progressEvents,
                detail: taskLabel
            )
        )
    }

    private func reportCancelled(
        processedCount: Int,
        totalCount: Int
    ) {
        report(
            LibraryCompletionProgress(
                phase: .cancelled,
                processedCount: processedCount,
                totalCount: totalCount,
                currentTrackTitle: nil,
                currentArtist: nil,
                currentAlbum: nil,
                currentTaskLabel: nil,
                detail: "已取消，已完成的写入会保留"
            )
        )
    }

    private func makeResult(
        processedTrackCount: Int,
        metadataItemsFilledCount: Int,
        lyricsFilledTrackCount: Int,
        skippedExistingDataCount: Int,
        failures: [LibraryCompletionFailure],
        updatedTrackIDs: Set<UUID>,
        cancelled: Bool
    ) -> LibraryCompletionResult {
        LibraryCompletionResult(
            processedTrackCount: processedTrackCount,
            metadataItemsFilledCount: metadataItemsFilledCount,
            lyricsFilledTrackCount: lyricsFilledTrackCount,
            skippedExistingDataCount: skippedExistingDataCount,
            failureCount: failures.count,
            failures: failures,
            updatedTrackIDs: Array(updatedTrackIDs).sorted { $0.uuidString < $1.uuidString },
            cancelled: cancelled
        )
    }
}
