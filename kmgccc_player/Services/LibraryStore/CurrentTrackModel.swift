//
//  CurrentTrackModel.swift
//  kmgccc_player
//
//  The playing track of a v2 library as every Now Playing surface shows it
//  (design §8.2 "当前曲目"): one database snapshot of the current ID, read
//  again only for batches that touch that track or its album.
//

import Foundation
import MuciLibraryStore
import Observation

@MainActor
@Observable
final class CurrentTrackModel: NowPlayingContentSource {
    typealias Read = @Sendable (String) async throws -> Snapshot<NowPlayingTrack?>
    typealias ConvertLRC = @Sendable (String) async -> String?

    /// The followed track as last read; nil before the first read or when
    /// the track is gone.
    private(set) var track: NowPlayingTrack?
    /// The TTML document surfaces show: the track's TTML, else its LRC (or
    /// legacy text) converted, as v1 shows it.
    private(set) var lyricsDocument: String?

    @ObservationIgnored var onContentChanged: (@MainActor (UUID) -> Void)?
    @ObservationIgnored private let read: Read
    @ObservationIgnored private let convertLRC: ConvertLRC
    /// The last conversion, so re-reads of an unchanged track do not convert again.
    @ObservationIgnored private var convertedLRC: (lrc: String, ttml: String?)?
    @ObservationIgnored private var followedID: String?
    /// `change_seq` of `track`; batches at or below it are already in it.
    @ObservationIgnored private var loadedSeq: Int64 = -1
    /// Highest relevant batch seen while a read was running.
    @ObservationIgnored private var staleSince: Int64?
    @ObservationIgnored private var readTask: Task<Void, Never>?

    init(read: @escaping Read, convertLRC: @escaping ConvertLRC = CurrentTrackModel.convertWithTTMLConverter) {
        self.read = read
        self.convertLRC = convertLRC
    }

    // MARK: Following

    /// Follows `id`; a new ID starts a read.
    func follow(_ id: String?) {
        guard id != followedID else { return }
        readTask?.cancel()
        readTask = nil
        followedID = id
        track = nil
        lyricsDocument = nil
        loadedSeq = -1
        staleSince = nil
        if id != nil { startRead() }
    }

    /// One change event from the session (design §8.2 rules 2–5).
    func apply(_ event: ChangeEvent) {
        guard let followedID else { return }
        switch event {
        case .overflow(let seq):
            invalidate(at: seq)
        case .batch(let batch):
            guard batch.seq > loadedSeq else { return }
            let touches = track.map { $0.isAffected(by: batch) } ?? Self.touches(batch, id: followedID)
            if touches { invalidate(at: batch.seq) }
        }
    }

    // MARK: NowPlayingContentSource

    func content(for track: Track, startsReads: Bool) -> NowPlayingTrackContent {
        let id = track.id.uuidString
        if startsReads { follow(id) }
        guard let loaded = self.track, loaded.id == id else {
            return NowPlayingTrackContent(
                title: track.title,
                artist: track.artist,
                album: track.album.isEmpty ? nil : track.album,
                artworkData: nil,
                artworkSource: nil,
                artworkIdentity: "\(id):loading",
                // Still reading; a finished read that found nothing is not loading.
                isArtworkLoading: followedID == id && loadedSeq < 0,
                lyricsText: nil,
                lyricsTimeOffsetMs: track.lyricsTimeOffsetMs,
                motionArtwork: nil,
                tallMotionArtwork: nil,
                audioProperties: track.audioProperties
            )
        }
        return Self.content(loaded, lyricsDocument: lyricsDocument, trackID: track.id, audioProperties: track.audioProperties)
    }

    func prepare(_ track: Track) async -> Bool {
        follow(track.id.uuidString)
        await readTask?.value
        return !Task.isCancelled
    }

    // Content lives in the model, not in the queue's `Track`s.
    func retire(_ track: Track, isInUse: @escaping @MainActor (UUID) -> Bool) {}
    func trim(_ queue: [Track], isInUse: @escaping @MainActor (UUID) -> Bool) async {}

    func reset() {
        follow(nil)
    }

    func close() {
        reset()
        onContentChanged = nil
    }

    // MARK: Reading

    private func invalidate(at seq: Int64) {
        if readTask != nil {
            staleSince = max(staleSince ?? seq, seq)
        } else {
            startRead()
        }
    }

    private func startRead() {
        guard let id = followedID else { return }
        let read = read
        readTask = Task { @MainActor [weak self] in
            let snapshot = try? await read(id)
            guard !Task.isCancelled, let self, self.followedID == id else { return }
            guard let snapshot else {
                self.readTask = nil
                return
            }
            // Conversion is part of the read: a staged switch waits for it.
            let document = await self.lyricsDocument(for: snapshot.value)
            guard !Task.isCancelled, self.followedID == id else { return }
            self.readTask = nil
            if snapshot.seq >= self.loadedSeq {
                self.loadedSeq = snapshot.seq
                if self.track != snapshot.value || self.lyricsDocument != document {
                    self.track = snapshot.value
                    self.lyricsDocument = document
                    if let uuid = UUID(uuidString: id) { self.onContentChanged?(uuid) }
                }
            }
            if let stale = self.staleSince {
                self.staleSince = nil
                if stale > snapshot.seq { self.startRead() }
            }
        }
    }

    private func lyricsDocument(for track: NowPlayingTrack?) async -> String? {
        guard let track else { return nil }
        if let ttml = LyricsFormatSupport.normalizedTTMLText(track.lyrics.first { $0.format == .ttml }?.text) {
            return ttml
        }
        for lyrics in track.lyrics where lyrics.format != .ttml {
            if let ttml = LyricsFormatSupport.normalizedTTMLText(lyrics.text) { return ttml }
            guard LyricsFormatSupport.looksLikeLRC(lyrics.text) else { continue }
            if let converted = convertedLRC, converted.lrc == lyrics.text { return converted.ttml }
            let ttml = await convertLRC(lyrics.text)
            convertedLRC = (lyrics.text, ttml)
            return ttml
        }
        return nil
    }

    nonisolated static func convertWithTTMLConverter(_ lrc: String) async -> String? {
        do {
            let converted = try await TTMLConverter.shared.convertToTTML(rawLyrics: lrc, stripMetadata: true)
            return LyricsFormatSupport.normalizedTTMLText(converted)
        } catch {
            Log.warning("[CurrentTrack] LRC conversion failed: \(error.localizedDescription)", category: .lyrics)
            return nil
        }
    }

    /// Before the first read the album is unknown: only the track's own
    /// changes count, and the read that follows picks up the rest.
    private static func touches(_ batch: LibraryChangeBatch, id: String) -> Bool {
        batch.tracksUpdated[id] != nil || batch.tracksDeleted.contains(id) || batch.stats.contains(id)
            || batch.media.contains(id) || batch.resources.contains(id)
    }

    // MARK: Presentation content

    static func content(
        _ track: NowPlayingTrack, lyricsDocument: String?, trackID: UUID, audioProperties: TrackAudioProperties?
    ) -> NowPlayingTrackContent {
        let artworkSource = track.artwork.flatMap { artwork in
            TrackArtworkSource(
                trackID: trackID,
                artworkFileName: nil,
                artworkFileURL: artwork.url,
                inlineArtworkData: nil,
                // Content-addressed files never change in place.
                artworkFileSnapshot: TrackArtworkFileSnapshot(
                    url: artwork.url, fileSize: artwork.byteSize, modificationTimeNanoseconds: 0)
            )
        }
        func motion(_ variant: String) -> MotionArtworkResource? {
            track.motion.first { $0.variant == variant }.map {
                MotionArtworkResource(
                    url: $0.url,
                    startTime: Double($0.loopStartMs ?? 0) / 1000,
                    duration: Double($0.loopDurationMs ?? 0) / 1000)
            }
        }
        return NowPlayingTrackContent(
            title: track.title,
            artist: track.artist,
            album: track.album.isEmpty ? nil : track.album,
            artworkData: nil,
            artworkSource: artworkSource,
            artworkIdentity: "\(track.id):\(track.artwork?.hash ?? "no-artwork")",
            isArtworkLoading: false,
            lyricsText: lyricsDocument,
            lyricsTimeOffsetMs: Double(track.lyricsOffsetMs),
            motionArtwork: motion("square"),
            tallMotionArtwork: motion("tall"),
            audioProperties: audioProperties
        )
    }
}
