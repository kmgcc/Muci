//
//  ExternalPlaybackMetadataStore.swift
//  myPlayer2
//
//  Central resolver/cache for metadata coming from external playback sources.
//  Records here are cache; the user's choices are in `ExternalPlaybackChoices`.
//

import Foundation
import MuciFoundation
import MuciLibraryStore
import MuciMetadata
import MuciModels
import MuciTheme

@Observable
@MainActor
public final class ExternalPlaybackMetadataStore {
    private let storage: LibraryStorageLocations
    private let choices: ExternalPlaybackChoices
    private let fileManager: FileManager
    private let matchResolver = ExternalPlaybackMatchResolver()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private var records: [String: ExternalPlaybackCacheRecord] = [:]
    private var lastCacheLogAt: [String: Date] = [:]
    private var artworkWriteCounter = 0

    init(
        storage: LibraryStorageLocations,
        choices: ExternalPlaybackChoices,
        fileManager: FileManager = .default
    ) {
        self.storage = storage
        self.choices = choices
        self.fileManager = fileManager
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
        records = Self.load(
            [String: ExternalPlaybackCacheRecord].self,
            from: storage.externalPlaybackMetadataURL.appendingPathComponent("records.json"),
            decoder: decoder
        ) ?? [:]
    }

    func effectiveMetadata(for raw: ExternalPlaybackRawMetadata) -> ExternalPlaybackEffectiveMetadata {
        let override = choices.override(for: raw.stableKey)
        return ExternalPlaybackEffectiveMetadata(
            title: nonEmpty(override?.title) ?? raw.title,
            artist: nonEmpty(override?.artist) ?? raw.artist,
            album: nonEmpty(override?.album) ?? raw.album,
            usesOverride: override?.isEmpty == false
        )
    }

    public func override(for stableKey: String) -> ExternalPlaybackMatchOverride? {
        choices.override(for: stableKey)
    }

    @discardableResult
    public func saveOverride(_ override: ExternalPlaybackMatchOverride, for stableKey: String) -> Bool {
        let overridesWritten = choices.save(override, for: item(stableKey))
        // Do NOT wipe records here — record validity is checked via fingerprint in resolve().
        // Wiping records would discard network artwork and auto-lyrics caches unnecessarily.
        // However, if the metadata override changed, auto-lyrics may be stale; we clear only auto-lyrics.
        if let existing = records[stableKey],
           existing.overrideFingerprint != override.fingerprint {
            _ = updateRecord(stableKey: stableKey) { record in
                record.networkLyrics = nil
                record.lyricsSource = nil
            }
        }
        let recordsWritten = persistRecords()
        return overridesWritten && recordsWritten
    }

    public func clearOverride(for stableKey: String) {
        choices.forget(stableKey)
        records.removeValue(forKey: stableKey)
        persistRecords()
    }

    /// Names the song in the list of choices.
    private func item(_ stableKey: String) -> ExternalItem {
        let raw = records[stableKey]?.input
        return ExternalItem(key: stableKey, title: nonEmpty(raw?.title), artist: nonEmpty(raw?.artist), album: raw?.album,
                            durationMs: raw.flatMap { $0.duration > 0 ? Int64($0.duration * 1000) : nil }, lastSeenAt: LibraryStore.nowMs())
    }

    // MARK: - Artwork

    /// The picture the user picked for this song.
    func chosenArtwork(for stableKey: String) -> Data? { choices.artwork(for: stableKey) }

    public func chooseArtwork(_ data: Data, for stableKey: String) -> Bool { choices.chooseArtwork(data, for: item(stableKey)) }

    public func clearArtwork(for stableKey: String) -> Bool { choices.clearArtwork(forKey: stableKey) }

    func resolve(
        raw: ExternalPlaybackRawMetadata,
        library: (any ExternalLibraryMatching)?
    ) async -> ExternalPlaybackResolution {
        let stableKey = raw.stableKey
        let effective = effectiveMetadata(for: raw)
        let overrideFingerprint = choices.override(for: stableKey)?.fingerprint
        let libraryFingerprint = await library?.revision() ?? ""

        if let cached = records[stableKey],
           cached.isCurrentVersion,
           cached.overrideFingerprint == overrideFingerprint,
           cached.libraryFingerprint == libraryFingerprint {
            let track = if let id = cached.matchResult.trackID { await library?.track(id) } else { Track?.none }
            logCacheEventOnce("hit:\(stableKey)", message: "[ExternalPlayback] cache hit \(stableKey) status=\(cached.matchResult.status.rawValue) score=\(String(format: "%.2f", cached.matchResult.confidence))")
            return ExternalPlaybackResolution(
                raw: raw,
                effective: effective,
                stableKey: stableKey,
                matchedTrack: track,
                matchResult: cached.matchResult,
                cacheRecord: cached,
                cacheHit: true
            )
        }

        let candidates = await library?.candidates(title: effective.title, artist: effective.artist) ?? []
        let result = await matchResolver.bestLocalMatch(
            raw: raw,
            effective: effective,
            candidates: candidates
        )
        let matchedTrack = if let id = result.trackID { await library?.track(id) } else { Track?.none }
        let now = Date()
        let record = ExternalPlaybackCacheRecord(
            version: ExternalPlaybackCacheRecord.currentVersion,
            stableKey: stableKey,
            input: raw,
            effective: effective,
            overrideFingerprint: overrideFingerprint,
            libraryFingerprint: libraryFingerprint,
            matchResult: result,
            artworkSource: records[stableKey]?.artworkSource,
            lyricsSource: records[stableKey]?.lyricsSource,
            networkArtworkFileName: records[stableKey]?.networkArtworkFileName,
            networkLyrics: records[stableKey]?.networkLyrics,
            manualLyricsFingerprint: choices.override(for: stableKey)?.manualLyricsFingerprint,
            createdAt: records[stableKey]?.createdAt ?? now,
            updatedAt: now
        )
        records[stableKey] = record
        persistRecords()
        logCacheEventOnce("resolve:\(stableKey)", message: "[ExternalPlayback] resolved \(stableKey) status=\(result.status.rawValue) score=\(String(format: "%.2f", result.confidence)) reason=\(result.reason)")

        return ExternalPlaybackResolution(
            raw: raw,
            effective: effective,
            stableKey: stableKey,
            matchedTrack: matchedTrack,
            matchResult: result,
            cacheRecord: record,
            cacheHit: false
        )
    }

    func cachedNetworkArtwork(for stableKey: String) -> Data? {
        guard let fileName = records[stableKey]?.networkArtworkFileName else { return nil }
        let currentURL = artworkCacheDirectory().appendingPathComponent(fileName)
        if let data = try? Data(contentsOf: currentURL) {
            touchItem(at: currentURL)
            return data
        }
        return nil
    }

    func cachedArtwork(for stableKey: String, source: String) -> Data? {
        guard records[stableKey]?.artworkSource == source else { return nil }
        return cachedNetworkArtwork(for: stableKey)
    }

    @discardableResult
    func storeNetworkArtwork(_ data: Data, for stableKey: String, source: String) -> Bool {
        guard !data.isEmpty else { return true }
        let fileName = "\(sanitize(stableKey))-\(ArtworkAssetStore.checksum(for: data)).img"
        let directory = artworkCacheDirectory()
        let fileURL = directory.appendingPathComponent(fileName)
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // Do not point the index at a file that is not on disk.
            Log.error(
                "[ExternalPlayback] failed to cache artwork for \(stableKey): \(error.localizedDescription)",
                category: .library
            )
            return false
        }
        let indexed = updateRecord(stableKey: stableKey) { record in
            record.networkArtworkFileName = fileName
            record.artworkSource = source
        }
        recordArtworkWriteAndTrimIfNeeded()
        return indexed
    }

    private func touchItem(at url: URL) {
        try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    private func recordArtworkWriteAndTrimIfNeeded() {
        artworkWriteCounter += 1
        guard artworkWriteCounter.isMultiple(of: 10) else { return }
        trimDiskCaches()
    }

    func trimDiskCaches() {
        let result = DiskCacheRetention.trim(
            at: artworkCacheDirectory(),
            maxBytes: DiskCacheBudget.externalPlaybackArtwork.maxBytes,
            targetFraction: DiskCacheBudget.externalPlaybackArtwork.targetFraction,
            maxAge: DiskCacheBudget.externalPlaybackArtwork.maxAge,
            fileManager: fileManager
        )
        if result.removedFileCount > 0 {
            Log.debug(
                "[ExternalPlayback] artwork trim removedFiles=\(result.removedFileCount) removedBytes=\(result.removedBytes)",
                category: .perf
            )
        }
    }

    // MARK: - Lyrics Cache (Manual Locked + Auto)

    /// Returns manually-selected lyrics if present and non-empty.
    public func manualLyrics(for stableKey: String) -> String? {
        choices.override(for: stableKey)?.manuallySelectedLyrics?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? choices.override(for: stableKey)?.manuallySelectedLyrics
            : nil
    }

    /// True when the user has made a manual lyrics decision for this key -
    /// either locked specific lyrics or explicitly cleared them. When true,
    /// local/auto lyrics fallback must be suppressed so a "clear" sticks.
    public func hasManualLyricsDecision(for stableKey: String) -> Bool {
        choices.override(for: stableKey)?.manuallySelectedLyrics != nil
    }

    @discardableResult
    public func saveManualLyrics(_ lyrics: String, source: String, for stableKey: String) -> Bool {
        var override = choices.override(for: stableKey) ?? ExternalPlaybackMatchOverride(updatedAt: Date())
        override.manuallySelectedLyrics = lyrics
        override.manuallySelectedLyricsSource = source
        override.updatedAt = Date()
        let overridesWritten = choices.save(override, for: item(stableKey))
        // Also stamp the record so resolve() knows manual lyrics are present.
        let recordWritten = updateRecord(stableKey: stableKey) { record in
            record.manualLyricsFingerprint = override.manualLyricsFingerprint
        }
        return overridesWritten && recordWritten
    }

    /// Returns auto-fetched network lyrics (excluding manual lock and empty noResult markers).
    func cachedAutoLyrics(for stableKey: String) -> String? {
        guard let record = records[stableKey] else { return nil }
        guard let lyrics = record.networkLyrics else { return nil }
        let trimmed = lyrics.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // If the cached lyrics came from a manual lock that was later promoted to override,
        // treat it as manual (return nil here so the manual path takes it).
        if record.lyricsSource == "manualOverride" {
            return nil
        }
        return lyrics
    }

    func storeNetworkLyrics(_ lyrics: String, for stableKey: String, source: String) {
        // Ensure a record exists before updating (create stub if needed)
        if records[stableKey] == nil {
            let now = Date()
            records[stableKey] = ExternalPlaybackCacheRecord(
                version: ExternalPlaybackCacheRecord.currentVersion,
                stableKey: stableKey,
                input: ExternalPlaybackRawMetadata(source: .appleMusic, title: "", artist: "", duration: 0),
                effective: ExternalPlaybackEffectiveMetadata(title: "", artist: "", usesOverride: false),
                overrideFingerprint: choices.override(for: stableKey)?.fingerprint,
                libraryFingerprint: "",
                matchResult: ExternalPlaybackMatchResult(status: .noResult, trackID: nil, confidence: 0, reason: "stub"),
                artworkSource: nil,
                lyricsSource: nil,
                networkArtworkFileName: nil,
                networkLyrics: nil,
                manualLyricsFingerprint: choices.override(for: stableKey)?.manualLyricsFingerprint,
                createdAt: now,
                updatedAt: now
            )
        }
        updateRecord(stableKey: stableKey) { record in
            record.networkLyrics = lyrics
            record.lyricsSource = source
        }
    }

    func updateArtworkSource(_ source: String, for stableKey: String) {
        updateRecord(stableKey: stableKey) { record in
            record.artworkSource = source
        }
    }

    func updateLyricsSource(_ source: String, for stableKey: String) {
        updateRecord(stableKey: stableKey) { record in
            record.lyricsSource = source
        }
    }

    public func clearAutomaticCaches() async {
        records = [:]
        persistRecords()
        let directory = artworkCacheDirectory()
        await Task.detached(priority: .utility) {
            Self.removeArtworkFiles(at: directory)
        }.value
    }

    /// Returns whether the updated records reached disk; the metadata editor surfaces that
    /// result, other call sites ignore it.
    @discardableResult
    private func updateRecord(
        stableKey: String,
        mutate: (inout ExternalPlaybackCacheRecord) -> Void
    ) -> Bool {
        guard var record = records[stableKey] else { return true }
        mutate(&record)
        record.updatedAt = Date()
        records[stableKey] = record
        return persistRecords()
    }

    @discardableResult
    private func persistRecords() -> Bool {
        persist(
            records,
            to: storage.externalPlaybackMetadataURL.appendingPathComponent("records.json")
        )
    }

    @discardableResult
    private func persist<T: Encodable>(_ value: T, to url: URL) -> Bool {
        let data: Data
        do {
            data = try encoder.encode(value)
        } catch {
            Log.error(
                "[ExternalPlayback] failed to encode \(url.lastPathComponent): \(error.localizedDescription)",
                category: .library
            )
            return false
        }
        do {
            try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            Log.error(
                "[ExternalPlayback] failed to write \(url.path): \(error.localizedDescription)",
                category: .library
            )
            return false
        }
    }

    private static func load<T: Decodable>(
        _ type: T.Type,
        from url: URL,
        decoder: JSONDecoder
    ) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(type, from: data)
    }

    private func artworkCacheDirectory() -> URL {
        storage.externalPlaybackArtworkURL
    }

    private nonisolated static func removeArtworkFiles(at directory: URL) {
        let fileManager = FileManager.default
        guard let files = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        for url in files {
            try? fileManager.removeItem(at: url)
        }
    }

    private func sanitize(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        return value.unicodeScalars.map { allowed.contains($0) ? String($0) : "-" }.joined()
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : value
    }

    private func logCacheEventOnce(_ key: String, message: String) {
        let now = Date()
        if let last = lastCacheLogAt[key], now.timeIntervalSince(last) < 30 {
            return
        }
        lastCacheLogAt[key] = now
        Log.info(message, category: .playback)
    }
}

actor ExternalPlaybackMatchResolver {
    func bestLocalMatch(
        raw: ExternalPlaybackRawMetadata,
        effective: ExternalPlaybackEffectiveMetadata,
        candidates: [ExternalPlaybackTrackCandidate]
    ) -> ExternalPlaybackMatchResult {
        let sourceTitle = ExternalPlaybackTextNormalizer.normalize(effective.title)
        let sourceArtist = ExternalPlaybackTextNormalizer.normalizeArtist(effective.artist)
        let sourceAlbum = ExternalPlaybackTextNormalizer.normalize(effective.album)

        var best: (candidate: ExternalPlaybackTrackCandidate, score: Double, reason: String)?

        for candidate in candidates {
            let title = ExternalPlaybackTextNormalizer.normalize(candidate.title)
            let titleScore = ExternalPlaybackTextNormalizer.stringSimilarity(sourceTitle, title)
            guard ExternalPlaybackTextNormalizer.titleAccepted(source: sourceTitle, candidate: title) else { continue }

            let artist = ExternalPlaybackTextNormalizer.normalizeArtist(candidate.artist)
            let artistScore = ExternalPlaybackTextNormalizer.artistSimilarity(sourceArtist, artist)
            guard artistScore >= 0.22 else { continue }

            if ExternalPlaybackTextNormalizer.hasObviousConflict(
                titleScore: titleScore,
                artistScore: artistScore,
                sourceDuration: raw.duration,
                candidateDuration: candidate.duration
            ) {
                continue
            }

            let album = ExternalPlaybackTextNormalizer.normalize(candidate.album)
            let albumScore = sourceAlbum.compact.isEmpty || album.compact.isEmpty
                ? 0.5
                : ExternalPlaybackTextNormalizer.stringSimilarity(sourceAlbum, album)
            let durationScore = ExternalPlaybackTextNormalizer.durationScore(
                source: raw.duration,
                candidate: candidate.duration
            )

            let score = titleScore * 0.46 + artistScore * 0.28 + durationScore * 0.18 + albumScore * 0.08
            let reason = "title=\(String(format: "%.2f", titleScore)) artist=\(String(format: "%.2f", artistScore)) duration=\(String(format: "%.2f", durationScore)) album=\(String(format: "%.2f", albumScore))"
            if best == nil || score > best!.score {
                best = (candidate, score, reason)
            }
        }

        guard let best else {
            return ExternalPlaybackMatchResult(
                status: .noResult,
                trackID: nil,
                confidence: 0,
                reason: "no candidate passed prefilter"
            )
        }

        guard best.score >= 0.72 else {
            return ExternalPlaybackMatchResult(
                status: .lowConfidenceRejected,
                trackID: nil,
                confidence: best.score,
                reason: best.reason
            )
        }

        return ExternalPlaybackMatchResult(
            status: .matched,
            trackID: best.candidate.id,
            confidence: best.score,
            reason: best.reason
        )
    }
}
