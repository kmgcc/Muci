//
//  CurrentTrackModel.swift
//  kmgccc_player
//
//  The playing track of a library as every Now Playing surface shows it
//  (design §8.2 "当前曲目"): one database snapshot of the current ID, read
//  again only for batches that touch that track or its album.
//

import Foundation
import MuciAudio
import MuciFoundation
import MuciLibraryStore
import MuciLyrics
import MuciModels
import Observation

@MainActor
@Observable
public final class CurrentTrackModel: NowPlayingContentSource {
    typealias Read = @Sendable (String) async throws -> Snapshot<NowPlayingTrack?>
    typealias ConvertLRC = @Sendable (String) async -> String?

    /// The followed track as last read; nil before the first read or when
    /// the track is gone.
    public private(set) var track: NowPlayingTrack?

    func isArtworkCleared(for trackID: UUID) -> Bool {
        guard let loaded = track, loaded.id == trackID.uuidString else { return false }
        return loaded.artworkCleared
    }

    func isLyricsCleared(for trackID: UUID) -> Bool {
        guard let loaded = track, loaded.id == trackID.uuidString else { return false }
        return loaded.lyricsCleared
    }
    /// The TTML document surfaces show: the track's TTML, else its LRC (or
    /// legacy text) converted.
    private(set) var lyricsDocument: String?

    @ObservationIgnored public var onContentChanged: (@MainActor (UUID) -> Void)?
    /// The playing song, or the next one, has no lyrics.
    @ObservationIgnored var onMissingLyrics: (@MainActor (String) -> Void)?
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

    /// The next song, read before it starts.
    private struct Upcoming {
        var id: String
        /// nil while it is read.
        var snapshot: Snapshot<NowPlayingTrack?>?
        var document: String?
        var staleSince: Int64 = -1
    }
    @ObservationIgnored private var upcoming: Upcoming?

    init(read: @escaping Read, convertLRC: @escaping ConvertLRC = CurrentTrackModel.convertStoredLRC) {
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
        guard id != nil else { return }
        if let upcoming, upcoming.id == id, let snapshot = upcoming.snapshot {
            self.upcoming = nil
            track = snapshot.value
            lyricsDocument = upcoming.document
            loadedSeq = snapshot.seq
        } else {
            if upcoming?.id == id { upcoming = nil }
            startRead()
        }
    }

    public func preload(_ track: Track) async {
        let id = track.id.uuidString
        guard id != followedID, upcoming?.id != id else { return }
        upcoming = Upcoming(id: id)
        let snapshot = try? await read(id)
        let document = await lyricsDocument(for: snapshot?.value)
        guard upcoming?.id == id, let stale = upcoming?.staleSince else { return }
        guard let snapshot, stale <= snapshot.seq else { return upcoming = nil }
        noteMissingLyrics(snapshot.value)
        upcoming?.snapshot = snapshot
        upcoming?.document = document
    }

    public func artwork(of tracks: [Track]) async -> [UUID: QueuedTrackArtwork] {
        var found: [UUID: QueuedTrackArtwork] = [:]
        for track in tracks {
            let id = track.id.uuidString
            let known = followedID == id ? self.track : upcoming.flatMap { $0.id == id ? $0.snapshot?.value : nil }
            var loaded = known
            if loaded == nil { loaded = (try? await read(id))?.value }
            guard let loaded else { continue }
            found[track.id] = QueuedTrackArtwork(cover: Self.artworkSource(loaded, trackID: track.id),
                                                 motion: ["square", "tall"].compactMap { Self.motion(loaded, $0) })
        }
        return found
    }

    /// One change event from the session (design §8.2 rules 2–5).
    func apply(_ event: ChangeEvent) {
        noteUpcomingChange(event)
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

    private func noteUpcomingChange(_ event: ChangeEvent) {
        guard let next = upcoming else { return }
        let seq: Int64
        switch event {
        case .overflow(let latest): seq = latest
        case .batch(let batch):
            guard next.snapshot?.value.map({ $0.isAffected(by: batch) }) ?? Self.touches(batch, id: next.id) else { return }
            seq = batch.seq
        }
        if let snapshot = next.snapshot {
            if seq > snapshot.seq { upcoming = nil }
        } else {
            upcoming?.staleSince = max(next.staleSince, seq)
        }
    }

    // MARK: NowPlayingContentSource

    public func content(for track: Track, startsReads: Bool) -> NowPlayingTrackContent {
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
                audioProperties: track.playing.audioProperties
            )
        }
        return Self.content(loaded, lyricsDocument: lyricsDocument, trackID: track.id, audioProperties: track.playing.audioProperties)
    }

    public func prepare(_ track: Track) async -> Bool {
        follow(track.id.uuidString)
        await readTask?.value
        return !Task.isCancelled
    }

    // Content lives in the model, not in the queue's `Track`s.
    public func retire(_ track: Track, isInUse: @escaping @MainActor (UUID) -> Bool) {}
    public func trim(_ queue: [Track], isInUse: @escaping @MainActor (UUID) -> Bool) async {}

    public func reset() {
        upcoming = nil
        follow(nil)
    }

    public func close() {
        reset()
        onContentChanged = nil
        onMissingLyrics = nil
    }

    // MARK: Reading

    /// A source of lyrics has become available.
    func askForLyrics() { noteMissingLyrics(track) }

    private func noteMissingLyrics(_ track: NowPlayingTrack?) {
        if let track, track.lyrics.isEmpty, !track.lyricsCleared { onMissingLyrics?(track.id) }
    }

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
            self.noteMissingLyrics(snapshot.value)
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

    nonisolated static func convertStoredLRC(_ lrc: String) async -> String? {
        do {
            return try await LyricsTTMLConverter.ttml(from: lrc, options: .init(applyOffsetTag: false))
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
        NowPlayingTrackContent(
            title: track.title,
            artist: track.artist,
            album: track.album.isEmpty ? nil : track.album,
            artworkData: nil,
            artworkSource: artworkSource(track, trackID: trackID),
            artworkIdentity: "\(track.id):\(track.artwork?.hash ?? "no-artwork")",
            isArtworkLoading: false,
            lyricsText: lyricsDocument,
            lyricsTimeOffsetMs: Double(track.lyricsOffsetMs),
            motionArtwork: motion(track, "square"),
            tallMotionArtwork: motion(track, "tall"),
            audioProperties: audioProperties,
            language: track.language,
            labelOrCompany: track.labelOrCompany,
            description: track.detail.origin == .track ? track.detail.text : ""
        )
    }

    private static func artworkSource(_ track: NowPlayingTrack, trackID: UUID) -> TrackArtworkSource? {
        track.artwork.flatMap { artwork in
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
    }

    private static func motion(_ track: NowPlayingTrack, _ variant: String) -> MotionArtworkResource? {
        track.motion.first { $0.variant == variant }.map(MotionArtworkResource.init)
    }
}

extension MotionArtworkResource {
    public init(_ file: MotionFile) {
        self.init(url: file.url, startTime: Double(file.loopStartMs ?? 0) / 1000, duration: Double(file.loopDurationMs ?? 0) / 1000)
    }
}
