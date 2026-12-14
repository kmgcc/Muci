//
//  TrackFileNowPlayingContent.swift
//  kmgccc_player
//
//  v1 Now Playing content: the cover file and lyric sidecars beside a
//  `Track`, loaded into the track itself and released when it retires.
//  Replaced by `CurrentTrackModel`; archived with the v1 read paths (4a).
//

import Foundation

// Keep exact inputs so the presentation timer can compare without rebuilding digests.
nonisolated struct PlaybackLyricsCacheKey: Equatable, Sendable {
    let trackID: UUID
    let lyricsText: String?
    let ttmlLyricText: String?
    let lyricsFileName: String?
    let ttmlLyricsFileName: String?
}

nonisolated struct PlaybackSidecarHydrationKey: Equatable, Sendable {
    let trackID: UUID
    let libraryRoot: String
    let ttmlURL: URL?
    let fallbackURL: URL?
}

nonisolated struct PlaybackSidecarRetryState {
    private var lastKey: PlaybackSidecarHydrationKey?
    private var nextAttemptUptime: TimeInterval = 0

    mutating func begin(_ key: PlaybackSidecarHydrationKey, uptime: TimeInterval) -> Bool {
        guard key != lastKey || uptime >= nextAttemptUptime else { return false }
        lastKey = key
        nextAttemptUptime = uptime + 5
        return true
    }
}

@MainActor
final class TrackFileNowPlayingContent: NowPlayingContentSource {
    var onContentChanged: (@MainActor (UUID) -> Void)?

    private var cachedLyricsKey: PlaybackLyricsCacheKey?
    private var cachedLyricsText: String?
    // Inline source keys checksum the full payload; reuse while its inputs stay unchanged.
    private var cachedArtworkSource: TrackArtworkSource?
    private let artworkFileProbe = TrackArtworkFileProbe()
    private var sidecarHydrationTask: Task<Void, Never>?
    private var sidecarHydrationTaskID: UUID?
    private var sidecarHydrationKey: PlaybackSidecarHydrationKey?
    private var sidecarRetryState = PlaybackSidecarRetryState()
    private var retiredTracks: [UUID: (track: Track, isInUse: @MainActor (UUID) -> Bool)] = [:]
    private var retiredTrackReleaseTask: Task<Void, Never>?
    /// Last LRC text sent for conversion, so a failed one is not retried
    /// on every presentation tick.
    private var lrcConversionKey: (trackID: UUID, lrc: String)?
    private var lrcConversionTask: Task<Void, Never>?

    func content(for track: Track, startsReads: Bool) -> NowPlayingTrackContent {
        let artworkData = track.artworkData
        let artworkFileSnapshot = artworkFileProbe.snapshot(for: track)
        let artworkSource: TrackArtworkSource?
        if let cachedSource = cachedArtworkSource,
           cachedSource.matches(
               trackID: track.id,
               artworkFileName: track.artworkFileName,
               artworkFileSnapshot: artworkFileSnapshot,
               inlineArtworkData: artworkData
           ) {
            artworkSource = cachedSource
        } else {
            artworkSource = track.trackArtworkSource(
                fallbackData: artworkData,
                fileSnapshot: artworkFileSnapshot
            )
            cachedArtworkSource = artworkSource
        }
        if startsReads {
            scheduleSidecarHydrationIfNeeded(for: track)
        }
        return NowPlayingTrackContent(
            title: track.title,
            artist: track.artist,
            album: track.album.isEmpty ? nil : track.album,
            artworkData: artworkData,
            artworkSource: artworkSource,
            artworkIdentity: [
                track.id.uuidString,
                track.artworkFileName ?? "no-file",
                ArtworkDataFingerprint.sampledString(for: artworkData),
            ].joined(separator: ":"),
            isArtworkLoading: artworkData?.isEmpty != false
                && artworkSource?.artworkFileURL == nil
                && artworkFileProbe.isResolving,
            lyricsText: preferredLyricsText(for: track, startsReads: startsReads),
            lyricsTimeOffsetMs: track.lyricsTimeOffsetMs,
            motionArtwork: track.storedMotionArtworkResource,
            tallMotionArtwork: track.tallStoredMotionArtworkResource,
            audioProperties: track.audioProperties
        )
    }

    /// Loads a local track's sidecar lyrics before its presentation becomes
    /// visible. The document then installs once, with final content, instead
    /// of being cleared and replaced when hydration completes later.
    func prepare(_ track: Track) async -> Bool {
        if track.ttmlLyricText?.isEmpty != false && track.lyricsText?.isEmpty != false
            && (track.resolvedTTMLURL() != nil || track.resolvedLyricsURL() != nil) {
            _ = await track.loadTTMLLyricsOffMainIfNeeded()
            guard !Task.isCancelled else { return false }
            if track.ttmlLyricText?.isEmpty != false {
                _ = await track.loadLyricsOffMainIfNeeded()
            }
            guard !Task.isCancelled else { return false }
        }
        // An LRC-only track shows its lyrics converted, on the first frame.
        if track.ttmlLyricText?.isEmpty != false, let lrc = Self.nonEmpty(track.lyricsText),
           LyricsFormatSupport.normalizedTTMLText(lrc) == nil, LyricsFormatSupport.looksLikeLRC(lrc) {
            let ttml = await Self.convertLRC(lrc)
            guard !Task.isCancelled else { return false }
            if let ttml, track.lyricsText == lrc { Self.adopt(ttml, into: track) }
        }
        _ = await artworkFileProbe.resolve(for: track)
        return !Task.isCancelled
    }

    func retire(_ track: Track, isInUse: @escaping @MainActor (UUID) -> Bool) {
        retiredTracks[track.id] = (track, isInUse)
        guard retiredTrackReleaseTask == nil else { return }
        retiredTrackReleaseTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while let trackID = self.retiredTracks.keys.first {
                guard !Task.isCancelled else { return }
                guard let retired = self.retiredTracks.removeValue(forKey: trackID) else { continue }
                await retired.track.releaseFileBackedResourcesAfterCheckingDisk {
                    !retired.isInUse(trackID)
                }
            }
            guard !Task.isCancelled else { return }
            self.retiredTrackReleaseTask = nil
        }
    }

    func trim(_ queue: [Track], isInUse: @escaping @MainActor (UUID) -> Bool) async {
        for (index, track) in queue.enumerated() {
            guard !Task.isCancelled else { return }
            await track.releaseFileBackedResourcesAfterCheckingDisk {
                !isInUse(track.id)
            }
            // Tracks without hydrated media return immediately. A large
            // queue must still give input and navigation a turn.
            if index.isMultiple(of: 32) { await Task.yield() }
        }
    }

    func reset() {
        retiredTrackReleaseTask?.cancel()
        retiredTrackReleaseTask = nil
        retiredTracks.removeAll()
        artworkFileProbe.reset()
        cachedArtworkSource = nil
        cachedLyricsKey = nil
        cachedLyricsText = nil
        sidecarHydrationTask?.cancel()
        sidecarHydrationTask = nil
        sidecarHydrationTaskID = nil
        sidecarHydrationKey = nil
        lrcConversionTask?.cancel()
        lrcConversionTask = nil
        lrcConversionKey = nil
    }

    func close() {
        reset()
        onContentChanged = nil
    }

    /// TTML first; legacy lyrics text is adopted as TTML when it already is
    /// TTML, or converted from LRC in the background.
    private func preferredLyricsText(for track: Track, startsReads: Bool) -> String? {
        if track.ttmlLyricText?.isEmpty != false, let legacy = Self.nonEmpty(track.lyricsText) {
            if let ttml = LyricsFormatSupport.normalizedTTMLText(legacy) {
                Self.adopt(ttml, into: track)
            } else if startsReads, LyricsFormatSupport.looksLikeLRC(legacy) {
                scheduleLRCConversion(for: track, lrc: legacy)
            }
        }
        let cacheKey = PlaybackLyricsCacheKey(
            trackID: track.id,
            lyricsText: track.lyricsText,
            ttmlLyricText: track.ttmlLyricText,
            lyricsFileName: track.lyricsFileName,
            ttmlLyricsFileName: track.ttmlLyricsFileName
        )
        if cachedLyricsKey == cacheKey {
            return cachedLyricsText
        }
        cachedLyricsKey = cacheKey
        cachedLyricsText = LyricsFormatSupport.normalizedTTMLText(track.ttmlLyricText)
        return cachedLyricsText
    }

    private func scheduleLRCConversion(for track: Track, lrc: String) {
        if let key = lrcConversionKey, key.trackID == track.id, key.lrc == lrc { return }
        lrcConversionKey = (track.id, lrc)
        lrcConversionTask?.cancel()
        let trackID = track.id
        lrcConversionTask = Task { @MainActor [weak self, weak track] in
            let ttml = await Self.convertLRC(lrc)
            guard !Task.isCancelled, let self, let track, track.id == trackID,
                  track.lyricsText == lrc, let ttml else { return }
            self.lrcConversionTask = nil
            Self.adopt(ttml, into: track)
            self.onContentChanged?(trackID)
        }
    }

    private static func convertLRC(_ lrc: String) async -> String? {
        do {
            let converted = try await TTMLConverter.shared.convertToTTML(rawLyrics: lrc, stripMetadata: true)
            guard let ttml = LyricsFormatSupport.normalizedTTMLText(converted) else {
                Log.warning("[NowPlayingContent] Legacy LRC conversion produced invalid TTML", category: .lyrics)
                return nil
            }
            return ttml
        } catch {
            Log.warning("[NowPlayingContent] Legacy LRC conversion failed: \(error.localizedDescription)", category: .lyrics)
            return nil
        }
    }

    /// The track keeps the TTML in memory and stops reading the legacy file.
    private static func adopt(_ ttml: String, into track: Track) {
        track.ttmlLyricText = ttml
        track.lyricsText = nil
        track.lyricsFileName = nil
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    /// Reads the lyric sidecars of a track that was not staged (the first
    /// track, or a refresh): TTML, else the legacy file for LRC conversion.
    private func scheduleSidecarHydrationIfNeeded(for track: Track) {
        guard track.ttmlLyricText?.isEmpty != false else { return }
        let trackID = track.id
        let ttmlURL = track.resolvedTTMLURL()
        let ttmlFallbackURL = track.resolvedLyricsURL().flatMap {
            $0.lastPathComponent.lowercased().hasSuffix(".ttml") ? $0 : nil
        }
        let needsLegacyLyrics = track.lyricsText?.isEmpty != false
            && ttmlFallbackURL == nil && track.resolvedLyricsURL() != nil
        guard ttmlURL != nil || ttmlFallbackURL != nil || needsLegacyLyrics else { return }
        let key = PlaybackSidecarHydrationKey(
            trackID: trackID, libraryRoot: track.libraryRootSnapshot,
            ttmlURL: ttmlURL, fallbackURL: ttmlFallbackURL
        )
        guard sidecarHydrationTask == nil || sidecarHydrationKey != key else { return }
        guard sidecarRetryState.begin(key, uptime: ProcessInfo.processInfo.systemUptime) else { return }

        sidecarHydrationTask?.cancel()
        let taskID = UUID()
        sidecarHydrationTaskID = taskID
        sidecarHydrationKey = key
        sidecarHydrationTask = Task(priority: .utility) { @MainActor [weak self, weak track] in
            let token = FirstUseHitchDiagnostics.begin(
                "PlaybackCoordinator.lyricsSidecarHydration",
                detail: "track=\(trackID.uuidString.prefix(8)) ttml=\(ttmlURL != nil || ttmlFallbackURL != nil)"
            )

            let ttml: String? = ttmlURL == nil && ttmlFallbackURL == nil ? nil : await Task.detached(priority: .utility) { @Sendable in
                LyricsSidecarReader.loadTTML(ttmlURL: ttmlURL, fallbackURL: ttmlFallbackURL)
            }.value

            defer {
                FirstUseHitchDiagnostics.end(
                    token,
                    detail: "ttmlChars=\(ttml?.count ?? 0)"
                )
                if self?.sidecarHydrationTaskID == taskID {
                    self?.sidecarHydrationTaskID = nil
                    self?.sidecarHydrationKey = nil
                    self?.sidecarHydrationTask = nil
                }
            }

            guard !Task.isCancelled, let self, let track, track.id == trackID,
                  self.sidecarHydrationTaskID == taskID,
                  track.libraryRootSnapshot == key.libraryRoot,
                  track.resolvedTTMLURL() == ttmlURL,
                  track.resolvedLyricsURL().flatMap({ $0.lastPathComponent.lowercased().hasSuffix(".ttml") ? $0 : nil }) == ttmlFallbackURL,
                  track.ttmlLyricText?.isEmpty != false else { return }
            if let ttml {
                track.ttmlLyricText = ttml
            } else if needsLegacyLyrics {
                // The next content read converts it (`preferredLyricsText`).
                guard await track.loadLyricsOffMainIfNeeded() != nil, !Task.isCancelled else { return }
            } else {
                return
            }
            self.cachedLyricsKey = nil
            self.onContentChanged?(trackID)
        }
    }

}

/// Reads lyric sidecar files without touching the main actor.
nonisolated enum LyricsSidecarReader {
    nonisolated static func loadTTML(ttmlURL: URL?, fallbackURL: URL?) -> String? {
        if let ttmlURL,
           let text = try? String(contentsOf: ttmlURL, encoding: .utf8),
           let ttml = LyricsFormatSupport.normalizedTTMLText(text) {
            return ttml
        }
        if let fallbackURL,
           fallbackURL.lastPathComponent.lowercased().hasSuffix(".ttml"),
           let text = try? String(contentsOf: fallbackURL, encoding: .utf8),
           let ttml = LyricsFormatSupport.normalizedTTMLText(text) {
            return ttml
        }
        return nil
    }
}
