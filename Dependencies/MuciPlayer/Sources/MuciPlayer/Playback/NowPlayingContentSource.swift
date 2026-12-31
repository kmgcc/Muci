//
//  NowPlayingContentSource.swift
//  kmgccc_player
//
//  The library half of the local Now Playing presentation: how the playing
//  track looks (text, cover, lyrics, motion artwork), read from wherever the
//  library keeps it. The coordinator owns timing and track-switch staging;
//  a content source owns reading (design §8.2 "当前曲目").
//

import Foundation
import MuciAudio
import MuciModels

/// What the library says about the playing track, as one value.
public struct NowPlayingTrackContent: Equatable {
    var title: String
    var artist: String
    var album: String?
    var artworkData: Data?
    var artworkSource: TrackArtworkSource?
    var artworkIdentity: String
    var isArtworkLoading: Bool
    /// The TTML document Now Playing shows; nil when there is none (yet).
    var lyricsText: String?
    var lyricsTimeOffsetMs: Double
    var motionArtwork: MotionArtworkResource?
    var tallMotionArtwork: MotionArtworkResource?
    var audioProperties: TrackAudioProperties?
    var language = ""
    var labelOrCompany = ""
    /// The song's own description.
    var description = ""
}

@MainActor
public protocol NowPlayingContentSource: AnyObject {
    /// Content of this track changed after a background read.
    var onContentChanged: (@MainActor (UUID) -> Void)? { get set }

    /// What is known now; never blocks. With `startsReads`, a background
    /// read for missing content starts here; a staged switch passes false
    /// because `prepare` owns that read.
    func content(for track: Track, startsReads: Bool) -> NowPlayingTrackContent

    /// Reads everything the first frame of a staged switch shows. False when
    /// cancelled.
    func prepare(_ track: Track) async -> Bool

    /// Reads the next song's content, lyrics included, so it is there when
    /// the song starts.
    func preload(_ track: Track) async

    /// Covers and motion artwork of songs around the playing one.
    func artwork(of tracks: [Track]) async -> [UUID: QueuedTrackArtwork]

    /// The track left playback and the screen: release what was loaded for
    /// it once `isInUse` says nobody took it back.
    func retire(_ track: Track, isInUse: @escaping @MainActor (UUID) -> Bool)

    /// Releases content loaded for queued tracks that are not in use.
    func trim(_ queue: [Track], isInUse: @escaping @MainActor (UUID) -> Bool) async

    /// Drops cached content, in-flight reads and pending releases (source
    /// switch, empty queue).
    func reset()

    /// Ends all work; the source is not used again.
    func close()
}

public struct QueuedTrackArtwork {
    var cover: TrackArtworkSource?
    var motion: [MotionArtworkResource]
}

extension NowPlayingContentSource {
    public func preload(_ track: Track) async {}
    public func artwork(of tracks: [Track]) async -> [UUID: QueuedTrackArtwork] { [:] }
}
