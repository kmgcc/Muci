//
//  LibraryMusicEnrichmentStore.swift
//  kmgccc_player
//
//  Catalog records and motion artwork of a v2 library's songs (design §6.3,
//  §7, §18). What providers said is kept as one JSON record per song; which
//  motion artwork a song shows is read from its links every time, so a
//  choice made anywhere else is seen at once. Keys of other apps' songs go
//  to the cache files.
//

import Foundation
import MuciLibraryStore

actor LibraryMusicEnrichmentStore: MusicEnrichmentStoring {
    private let library: LibraryStore
    /// Other apps' songs, and every song's catalog still image.
    private let cache: MusicEnrichmentStore
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private var isClosed = false
    /// One record change at a time: commands suspend this actor.
    private var isChanging = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(library: LibraryStore, cache: MusicEnrichmentStore) {
        self.library = library
        self.cache = cache
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        self.encoder = encoder
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder
    }

    private static func trackID(_ key: String) -> String? {
        guard key.hasPrefix("track:") else { return nil }
        return String(key.dropFirst(6))
    }

    // MARK: Records

    func load(key: String) async throws -> MusicEnrichmentRecord? {
        guard let id = Self.trackID(key) else { return try await cache.load(key: key) }
        guard !isClosed else { return nil }
        return try loadRecord(id, key: key)
    }

    private func loadRecord(_ id: String, key: String) throws -> MusicEnrichmentRecord? {
        guard let motion = try library.enrichmentMotion(id) else { return nil }
        var record = try storedRecord(key)
        if record == nil, motion.isTrackChosen || !motion.track.isEmpty, let track = try library.enrichmentTrack(id) {
            record = MusicEnrichmentRecord(query: Self.query(track))
        }
        return record.map { Self.applying(motion, to: $0) }
    }

    private func storedRecord(_ key: String) throws -> MusicEnrichmentRecord? {
        guard let stored = try library.enrichmentRecord(key) else { return nil }
        // A record no version can read is as good as none: it is looked up again.
        do { return try decoder.decode(MusicEnrichmentRecord.self, from: Data(stored.payload.utf8)) } catch {
            Log.warning("[MusicEnrichment] unreadable record ignored: \(error)", category: .library)
            return nil
        }
    }

    func save(_ record: MusicEnrichmentRecord) async throws {
        guard let id = Self.trackID(record.query.key) else { return try await cache.save(record) }
        guard !isClosed else { return }
        try await changing {
            guard let motion = try library.enrichmentMotion(id) else { return }
            try write(record)
            try await keepDownloads(of: record, trackID: id, motion: motion)
        }
    }

    /// Links are the truth about motion artwork; the record keeps none of it.
    private func write(_ input: MusicEnrichmentRecord) throws {
        var record = input
        record.assets = []
        record.manualMotionSelection = nil
        record.albumMotionIdentity = nil
        record.query.storedMotionArtwork = nil
        try library.saveEnrichmentRecord(record.query.key, payload: String(decoding: encoder.encode(record), as: UTF8.self))
    }

    func updateRecord(key: String, fallbackQuery: MusicEnrichmentQuery, alignQuery: Bool,
                      mutation: @Sendable (inout MusicEnrichmentRecord) throws -> Void) async throws -> MusicEnrichmentRecord {
        guard let id = Self.trackID(key) else {
            return try await cache.updateRecord(key: key, fallbackQuery: fallbackQuery, alignQuery: alignQuery, mutation: mutation)
        }
        guard !isClosed else { throw CancellationError() }
        return try await changing {
            try Task.checkCancellation()
            guard let motion = try library.enrichmentMotion(id) else { throw CommandError.notFound(id) }
            let stored = try loadRecord(id, key: key)
            var record = stored ?? Self.applying(motion, to: MusicEnrichmentRecord(query: fallbackQuery))
            if alignQuery {
                if record.version >= 2, Self.namesSameSong(record.query, fallbackQuery) {
                    record.query = fallbackQuery
                } else {
                    // Another song name now: what providers said no longer
                    // applies; the user's own values and choice do.
                    var fresh = MusicEnrichmentRecord(query: fallbackQuery)
                    fresh.manualAttributes = record.manualAttributes
                    fresh.manualMotionSelection = record.manualMotionSelection
                    fresh.assets = record.assets
                    record = fresh
                    try await cache.removeArtwork(key: key)
                }
                record.query.storedMotionArtwork = nil
            }
            let before = (choice: record.manualMotionSelection, assets: record.assets)
            try mutation(&record)
            record.updatedAt = Date()
            try write(record)
            if let choice = record.manualMotionSelection {
                if before.choice != choice || before.assets != record.assets {
                    try await library.chooseMotionArtwork(.track(id), record.assets.map(Self.link), source: Self.source(of: choice, record.assets))
                }
            } else if before.choice != nil || motion.isTrackChosen {
                try await library.resetMotionArtwork(.track(id))
            } else {
                try await keepDownloads(of: record, trackID: id, motion: motion)
            }
            return try resolved(record, trackID: id)
        }
    }

    private static func namesSameSong(_ a: MusicEnrichmentQuery, _ b: MusicEnrichmentQuery) -> Bool {
        a.title == b.title && a.artist == b.artist && a.album == b.album && a.albumArtist == b.albumArtist
            && abs(a.duration - b.duration) < 0.01 && a.appleSongID == b.appleSongID && a.appleAlbumID == b.appleAlbumID
            && a.isrc == b.isrc && a.storefront == b.storefront
    }

    /// Library records by key, then those of other apps' songs.
    func listRecords(offset: Int, limit: Int) async throws -> (records: [MusicEnrichmentRecord], nextOffset: Int?) {
        guard !isClosed else { return ([], nil) }
        let limit = max(1, min(100, limit))
        if offset < Self.cacheOffset {
            let page = try library.enrichmentRecords(offset: max(0, offset), limit: limit)
            let records = page.payloads.compactMap { try? decoder.decode(MusicEnrichmentRecord.self, from: Data($0.utf8)) }
            return (records, page.nextOffset ?? Self.cacheOffset)
        }
        let page = try await cache.listRecords(offset: offset - Self.cacheOffset, limit: limit)
        return (page.records, page.nextOffset.map { $0 + Self.cacheOffset })
    }

    /// Where a listing moves on from the library to the cache files.
    private static let cacheOffset = 1 << 40

    // MARK: Motion artwork

    func importMotion(from temporaryURL: URL, descriptor: MotionArtworkDescriptor, startTime: Double, duration: Double,
                      queryKey: String?, fileExtension: String, albumIdentity: String?) async throws -> StoredMotionArtwork? {
        guard queryKey.flatMap(Self.trackID) != nil || albumIdentity?.hasPrefix(Self.albumPrefix) == true else {
            return try await cache.importMotion(from: temporaryURL, descriptor: descriptor, startTime: startTime, duration: duration,
                                                queryKey: queryKey, fileExtension: fileExtension, albumIdentity: albumIdentity)
        }
        guard !isClosed else { return nil }
        let hash = try library.storeMotionFile(at: temporaryURL, width: descriptor.width, height: descriptor.height,
                                               durationMs: Self.milliseconds(startTime + duration))
        guard let url = try library.motionFileURL(hash: hash) else { return nil }
        return StoredMotionArtwork(kind: descriptor.kind, relativePath: Self.relativePath(url), sourceURL: descriptor.url,
                                   startTime: startTime, duration: duration, width: descriptor.width, height: descriptor.height)
    }

    func resolveMotion(in record: MusicEnrichmentRecord) async throws -> MusicEnrichmentRecord {
        guard let id = Self.trackID(record.query.key) else { return try await cache.resolveMotion(in: record) }
        return try resolved(record, trackID: id)
    }

    private func resolved(_ record: MusicEnrichmentRecord, trackID: String) throws -> MusicEnrichmentRecord {
        guard !isClosed, let motion = try library.enrichmentMotion(trackID) else { return record }
        return Self.applying(motion, to: record)
    }

    func albumMotionUpdatedAt(for record: MusicEnrichmentRecord) async throws -> Date? {
        guard let id = Self.trackID(record.query.key) else { return try await cache.albumMotionUpdatedAt(for: record) }
        guard !isClosed else { return nil }
        return try library.enrichmentMotion(id)?.album.compactMap(\.provenance.recordedAt).max()
            .map { Date(timeIntervalSince1970: Double($0) / 1000) }
    }

    func albumMotion(for record: MusicEnrichmentRecord, kind: String) async throws -> StoredMotionArtwork? {
        try await resolveMotion(in: record).assets.first { $0.kind == kind }
    }

    func albumMotionState(for record: MusicEnrichmentRecord) async throws -> AlbumMotionState? {
        guard let id = Self.trackID(record.query.key) else { return try await cache.albumMotionState(for: record) }
        guard !isClosed, let motion = try library.enrichmentMotion(id), let albumID = motion.albumID else { return nil }
        return AlbumMotionState(key: Self.albumPrefix + albumID, assets: motion.album.map(Self.asset), isUserSelected: motion.isAlbumChosen)
    }

    @discardableResult
    func setAlbumMotion(_ assets: [StoredMotionArtwork], userSelected: Bool, for record: MusicEnrichmentRecord) async throws -> String? {
        guard let id = Self.trackID(record.query.key) else { return try await cache.setAlbumMotion(assets, userSelected: userSelected, for: record) }
        guard !isClosed, let albumID = try library.enrichmentMotion(id)?.albumID else { return nil }
        if userSelected {
            try await library.chooseMotionArtwork(.album(albumID), assets.map(Self.link), source: Self.source(of: nil, assets))
        } else {
            try await library.resetMotionArtwork(.album(albumID))
        }
        return Self.albumPrefix + albumID
    }

    func saveAlbumMotion(_ asset: StoredMotionArtwork, for record: MusicEnrichmentRecord) async throws {
        guard let id = Self.trackID(record.query.key) else { return try await cache.saveAlbumMotion(asset, for: record) }
        guard !isClosed, let albumID = try library.enrichmentMotion(id)?.albumID else { return }
        try await link(asset, to: .album(albumID), foundIn: record)
    }

    /// Keeps automatic downloads that belong to the song itself: a music
    /// video, or any artwork of a song without an album. The album's own
    /// are saved by `saveAlbumMotion`.
    private func keepDownloads(of record: MusicEnrichmentRecord, trackID: String, motion: EnrichmentMotion) async throws {
        if motion.isTrackChosen {
            // One shape of the user's choice arrived later than the other.
            guard let choice = record.manualMotionSelection, !motion.track.isEmpty else { return }
            let linked = Set(motion.track.map(\.variant))
            let late = record.assets.filter { asset in
                !linked.contains(asset.kind) && choice.motion?.contains { $0.kind == asset.kind && $0.url == asset.sourceURL } == true
            }
            guard !late.isEmpty else { return }
            let all = motion.track.map(Self.asset) + late
            try await library.chooseMotionArtwork(.track(trackID), all.map(Self.link), source: Self.source(of: choice, all))
            return
        }
        for asset in record.assets where motion.albumID == nil || Self.isMusicVideo(asset, songDurationMs: motion.durationMs) {
            let link = Self.link(asset)
            guard !motion.track.contains(where: { $0.variant == link.variant && $0.hash == link.hash }) else { continue }
            try await self.link(asset, to: .track(trackID), foundIn: record)
        }
    }

    private func link(_ asset: StoredMotionArtwork, to owner: ResourceOwner, foundIn record: MusicEnrichmentRecord) async throws {
        let result = record.results.first { $0.motion?.contains { $0.url == asset.sourceURL } == true }
        let link = Self.link(asset)
        try await library.setMotionArtwork(
            owner, variant: link.variant, hash: link.hash, loopStartMs: link.loopStartMs, loopDurationMs: link.loopDurationMs,
            source: .network(provider: result?.source ?? "", itemID: result?.albumID, url: asset.sourceURL, confidence: result?.confidence,
                             matchKind: result?.matchKind, at: LibraryStore.nowMs()))
    }

    // MARK: Snapshots

    func importArtwork(_ data: Data, key: String) async throws { try await cache.importArtwork(data, key: key) }
    func removeArtwork(key: String) async throws { try await cache.removeArtwork(key: key) }

    func snapshot(_ input: MusicEnrichmentRecord) async -> MusicEnrichmentSnapshot {
        guard let id = Self.trackID(input.query.key) else { return await cache.snapshot(input) }
        let record = (try? resolved(input, trackID: id)) ?? input
        let root = library.rootURL
        func resource(_ kind: String) -> MotionArtworkResource? {
            guard let asset = record.assets.first(where: { $0.kind == kind }) else { return nil }
            let url = root.appendingPathComponent(asset.relativePath)
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            return MotionArtworkResource(url: url, startTime: asset.startTime, duration: asset.duration)
        }
        let lyrics = record.lyricsTTML
        return MusicEnrichmentSnapshot(
            record: record, squareArtwork: resource("square"), tallArtwork: resource("tall"),
            artworkData: await cache.artwork(key: record.query.key), lyricsTTML: lyrics, lyricsIdentity: lyrics.map(MusicEnrichmentStore.digest))
    }

    func close() async {
        isClosed = true
        await cache.close()
    }

    // MARK: One change at a time

    private func changing<Value>(_ body: () async throws -> Value) async throws -> Value {
        if isChanging { await withCheckedContinuation { waiting.append($0) } }
        isChanging = true
        defer {
            if waiting.isEmpty { isChanging = false } else { waiting.removeFirst().resume() }
        }
        return try await body()
    }

    // MARK: Conversions

    private static let albumPrefix = "album:"

    /// A library song as catalog lookups ask about it. The player builds the
    /// same query, so a record made while idle serves playback.
    static func query(_ track: EnrichmentTrack) -> MusicEnrichmentQuery {
        MusicEnrichmentQuery(key: "track:\(track.id)", title: track.title, artist: track.artist, album: track.album,
                             duration: Double(track.durationMs) / 1000, albumArtist: track.albumArtist, sourceAlbumIdentity: track.programScope)
    }

    private static func applying(_ motion: EnrichmentMotion, to input: MusicEnrichmentRecord) -> MusicEnrichmentRecord {
        var record = input
        record.query.storedMotionArtwork = nil
        record.albumMotionIdentity = nil
        if motion.isTrackChosen {
            record.assets = motion.track.map(asset)
            record.manualMotionSelection = choice(motion.track, keeping: input.manualMotionSelection)
            return record
        }
        record.manualMotionSelection = nil
        // A music video goes with its song; its album's loop does not mix in.
        guard motion.track.isEmpty else {
            record.assets = motion.track.map(asset)
            return record
        }
        record.assets = motion.album.map(asset).filter { motion.isAlbumChosen || !isMusicVideo($0, songDurationMs: motion.durationMs) }
        if let albumID = motion.albumID, !record.assets.isEmpty || motion.isAlbumChosen { record.albumMotionIdentity = albumPrefix + albumID }
        return record
    }

    /// The user's choice as the editors show it. The search result they
    /// picked names more than the links do, so it is kept while it fits.
    private static func choice(_ assets: [EnrichmentMotion.Asset], keeping picked: MusicEnrichmentResult?) -> MusicEnrichmentResult {
        let urls = Set(assets.map(sourceURL))
        if let picked, let offered = picked.motion, offered.isEmpty == urls.isEmpty, urls.isSubset(of: Set(offered.map(\.url))) { return picked }
        let first = assets.first?.provenance
        return MusicEnrichmentResult(
            source: first?.origin == ValueSource.Origin.userFile.rawValue ? "manualImport" : "manual", albumID: first?.providerItemID,
            motion: assets.map { MotionArtworkDescriptor(kind: $0.variant, url: sourceURL($0), width: $0.width, height: $0.height) })
    }

    private static func sourceURL(_ asset: EnrichmentMotion.Asset) -> String { asset.provenance.sourceURL ?? "motion:\(asset.hash)" }

    private static func asset(_ asset: EnrichmentMotion.Asset) -> StoredMotionArtwork {
        StoredMotionArtwork(
            kind: asset.variant, relativePath: relativePath(asset.url), sourceURL: sourceURL(asset),
            startTime: Double(asset.loopStartMs ?? 0) / 1000, duration: Double(asset.loopDurationMs ?? asset.durationMs ?? 0) / 1000,
            width: asset.width, height: asset.height)
    }

    private static func link(_ asset: StoredMotionArtwork) -> MotionLinkWrite {
        MotionLinkWrite(variant: asset.kind == "tall" ? "tall" : "square",
                        hash: URL(fileURLWithPath: asset.relativePath).deletingPathExtension().lastPathComponent,
                        loopStartMs: milliseconds(asset.startTime), loopDurationMs: milliseconds(asset.duration), sourceURL: asset.sourceURL)
    }

    /// `Motion/<hash prefix>/<hash>.<ext>`, as below the library folder.
    private static func relativePath(_ url: URL) -> String { url.pathComponents.suffix(3).joined(separator: "/") }

    private static func milliseconds(_ seconds: Double) -> Int64? { seconds.isFinite ? Int64((seconds * 1000).rounded()) : nil }

    private static func source(of choice: MusicEnrichmentResult?, _ assets: [StoredMotionArtwork]) -> ValueSource {
        let now = LibraryStore.nowMs()
        guard let first = assets.first else { return .user(at: now) }
        if first.sourceURL.hasPrefix("importedVideo:") { return .userFile(path: first.sourceURL, at: now) }
        return .network(provider: choice?.source ?? "appleWeb", itemID: choice?.albumID, url: first.sourceURL, confidence: choice?.confidence,
                        matchKind: choice?.matchKind, userSelected: true, at: now)
    }

    private static func isMusicVideo(_ asset: StoredMotionArtwork, songDurationMs: Int64) -> Bool {
        songDurationMs > 0 && MotionAudioAligner.isMusicVideo(songDuration: Double(songDurationMs) / 1000, videoDuration: asset.duration)
    }
}
