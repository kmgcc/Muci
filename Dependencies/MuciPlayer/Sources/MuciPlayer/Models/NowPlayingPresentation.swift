//
//  NowPlayingPresentation.swift
//  myPlayer2
//
//  Source-neutral playback state for UI presentation.
//

import Foundation
import MuciAudio
import MuciModels

public enum ExternalPlaybackConnectionState: String, Sendable {
    case waitingForData
    case connectedNoMetadata
    case runningHasData
    case runningTemporarilyUnavailable
    case unavailable
    case disconnected
}

public struct NowPlayingPresentation {
    public var metadataSources: [String: String] = [:]
    public var source: PlaybackSource
    public var localTrack: Track?
    public var localPlaybackOrderMode: PlaybackOrderMode? = nil
    public var title: String
    public var artist: String
    public var album: String?
    public var artworkData: Data?
    public var artworkDataChecksum: UInt64? = nil
    public var artworkIdentity: String?
    /// Precomputed for local playback so view task keys do not stat artwork files.
    public var localArtworkSourceKey: String? = nil
    /// Validated once by the playback owner and reused by rendering surfaces.
    public var localArtworkFileURL: URL? = nil
    public var artworkDisplayTrackID: UUID?
    public var isArtworkLoading: Bool
    public var duration: Double
    public var currentTime: Double
    public var audioOutputDelay: Double = 0
    public var isPlaying: Bool
    /// Playing, but waiting for a server.
    public var isBuffering: Bool = false
    public var volume: Double
    public var lyricsText: String?
    public var lyricsIdentity: String?
    public var appleMusicPlaybackMode: AppleMusicPlaybackMode?
    public var externalStableKey: String?
    public var externalRawTitle: String?
    public var externalRawArtist: String?
    public var externalRawAlbum: String?
    public var externalEffectiveTitle: String?
    public var externalEffectiveArtist: String?
    public var externalEffectiveAlbum: String?
    public var externalUsesOverride: Bool
    public var externalMatchConfidence: Double?
    public var externalLyricsStatusMessage: String?
    public var externalConnectionState: ExternalPlaybackConnectionState?
    public var externalLyricsTimeOffsetMs: Double? = nil
    /// Source-level visual delay in seconds, independent of the track's seek offset.
    public var externalLyricsDelay: Double = 0
    var lyricsIsPlaying: Bool? = nil
    var lyricsCurrentTimeOverride: Double? = nil
    public var isControlEnabled: Bool
    public var isSeekEnabled: Bool
    public var isVolumeControlEnabled: Bool
    public var isPlaybackModeControlEnabled: Bool
    public var emptyTitleKey: String
    public var musicEnrichment: MusicEnrichmentSnapshot? = nil
    public var externalMusicAttributes: [String: MusicMetadataValue]? = nil
    // Library content of the local track (`NowPlayingContentSource`), so
    // surfaces never read the queue's `Track` for what it looks like.
    public var localArtworkSource: TrackArtworkSource? = nil
    var localMotionArtwork: MotionArtworkResource? = nil
    var localTallMotionArtwork: MotionArtworkResource? = nil
    var localLyricsTimeOffsetMs: Double = 0
    public var localAudioProperties: TrackAudioProperties? = nil
    var artworkCleared: Bool = false
    var lyricsCleared: Bool = false

    /// What another App says about its song can be corrected.
    public var canEditExternalInfo: Bool {
        source.isExternal && externalStableKey != nil
    }

    /// The playing song's own offset, wherever it is kept.
    public var lyricsTimeOffsetMs: Double {
        let offset = source.isExternal ? externalLyricsTimeOffsetMs ?? 0 : localLyricsTimeOffsetMs
        return max(-15000, min(15000, offset))
    }

    /// Said in place of the lyrics while another App's song has none. The
    /// lyrics surface speaks for songs Muci plays.
    public var missingLyricsMessage: String? {
        guard source.isExternal,
              (lyricsText ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return externalLyricsStatusMessage ?? NSLocalizedString("lyrics.empty_state", comment: "")
    }

    var canUseEnrichmentArtwork: Bool {
        !artworkCleared && artworkData == nil && (source != .local || localArtworkFileURL == nil)
    }

    /// The local cover as surfaces load it: the library's file, with the
    /// inline bytes on screen (embedded or enrichment) as fallback.
    public var localDisplayArtworkSource: TrackArtworkSource? {
        guard source == .local, let trackID = artworkDisplayTrackID else { return nil }
        return TrackArtworkSource(
            trackID: trackID,
            artworkFileName: localArtworkSource?.artworkFileName,
            artworkFileURL: localArtworkSource?.artworkFileURL,
            inlineArtworkData: artworkData,
            artworkFileSnapshot: localArtworkSource?.artworkFileSnapshot
        )
    }

    public var motionArtwork: MotionArtworkResource? {
        musicEnrichment?.squareArtwork ?? (source == .local ? localMotionArtwork : nil)
    }
    public var tallMotionArtwork: MotionArtworkResource? {
        musicEnrichment?.tallArtwork ?? (source == .local ? localTallMotionArtwork : nil)
    }

    static let emptyLocal = NowPlayingPresentation(
        source: .local,
        localTrack: nil,
        title: "",
        artist: "",
        album: nil,
        artworkData: nil,
        artworkIdentity: nil,
        artworkDisplayTrackID: nil,
        isArtworkLoading: false,
        duration: 0,
        currentTime: 0,
        isPlaying: false,
        volume: AppSettings.shared.volume,
        lyricsText: nil,
        lyricsIdentity: nil,
        appleMusicPlaybackMode: nil,
        externalStableKey: nil,
        externalRawTitle: nil,
        externalRawArtist: nil,
        externalRawAlbum: nil,
        externalEffectiveTitle: nil,
        externalEffectiveArtist: nil,
        externalEffectiveAlbum: nil,
        externalUsesOverride: false,
        externalMatchConfidence: nil,
        externalLyricsStatusMessage: nil,
        externalConnectionState: nil,
        externalLyricsTimeOffsetMs: nil,
        lyricsIsPlaying: nil,
        lyricsCurrentTimeOverride: nil,
        isControlEnabled: false,
        isSeekEnabled: false,
        isVolumeControlEnabled: true,
        isPlaybackModeControlEnabled: true,
        emptyTitleKey: "mini.not_playing"
    )

    static let emptyAppleMusic = NowPlayingPresentation(
        source: .appleMusic,
        localTrack: nil,
        title: "",
        artist: "",
        album: nil,
        artworkData: nil,
        artworkIdentity: nil,
        artworkDisplayTrackID: nil,
        isArtworkLoading: false,
        duration: 0,
        currentTime: 0,
        isPlaying: false,
        volume: 1,
        lyricsText: nil,
        lyricsIdentity: nil,
        appleMusicPlaybackMode: nil,
        externalStableKey: nil,
        externalRawTitle: nil,
        externalRawArtist: nil,
        externalRawAlbum: nil,
        externalEffectiveTitle: nil,
        externalEffectiveArtist: nil,
        externalEffectiveAlbum: nil,
        externalUsesOverride: false,
        externalMatchConfidence: nil,
        externalLyricsStatusMessage: nil,
        externalConnectionState: .disconnected,
        externalLyricsTimeOffsetMs: nil,
        lyricsIsPlaying: nil,
        lyricsCurrentTimeOverride: nil,
        isControlEnabled: false,
        isSeekEnabled: false,
        isVolumeControlEnabled: true,
        isPlaybackModeControlEnabled: true,
        emptyTitleKey: "apple_music.not_running"
    )

    static let emptySystemNowPlaying = NowPlayingPresentation(
        source: .systemNowPlaying,
        localTrack: nil,
        title: "",
        artist: "",
        album: nil,
        artworkData: nil,
        artworkIdentity: nil,
        artworkDisplayTrackID: nil,
        isArtworkLoading: false,
        duration: 0,
        currentTime: 0,
        isPlaying: false,
        volume: 1,
        lyricsText: nil,
        lyricsIdentity: nil,
        appleMusicPlaybackMode: nil,
        externalStableKey: nil,
        externalRawTitle: nil,
        externalRawArtist: nil,
        externalRawAlbum: nil,
        externalEffectiveTitle: nil,
        externalEffectiveArtist: nil,
        externalEffectiveAlbum: nil,
        externalUsesOverride: false,
        externalMatchConfidence: nil,
        externalLyricsStatusMessage: nil,
        externalConnectionState: .disconnected,
        externalLyricsTimeOffsetMs: nil,
        lyricsIsPlaying: nil,
        lyricsCurrentTimeOverride: nil,
        isControlEnabled: false,
        isSeekEnabled: false,
        isVolumeControlEnabled: false,
        isPlaybackModeControlEnabled: false,
        emptyTitleKey: "system_now_playing.disconnected"
    )

    public var hasTrack: Bool {
        localTrack != nil || !title.isEmpty
    }

    var progress: Double {
        guard duration > 0 else { return 0 }
        return min(max(currentTime / duration, 0), 1)
    }

    var lyricsCurrentTime: Double {
        lyricsTime(at: currentTime)
    }

    func lyricsTime(at playbackTime: Double) -> Double {
        if let override = lyricsCurrentTimeOverride {
            return override
        }
        return max(0, playbackTime - max(0, audioOutputDelay) - externalLyricsDelay)
    }

    public var effectiveLyricsIsPlaying: Bool {
        lyricsPlaying(at: currentTime)
    }

    public func lyricsPlaying(at playbackTime: Double) -> Bool {
        let isPastDelay = externalLyricsDelay <= 0
            || lyricsCurrentTimeOverride != nil
            || playbackTime >= externalLyricsDelay
        return (lyricsIsPlaying ?? isPlaying) && isPastDelay
    }
}

extension NowPlayingPresentation {
    /// Compares fields that affect UI rendering, skipping expensive Data comparison.
    /// Artwork is assumed stable when track identity (lyricsIdentity / localTrack) is unchanged.
    func isEffectivelyEqual(to other: NowPlayingPresentation) -> Bool {
        currentTime == other.currentTime &&
        isEffectivelyEqualIgnoringCurrentTime(to: other)
    }

    /// Compares the stable presentation projection used by controls and metadata.
    /// Playback progress is intentionally excluded so a progress tick does not
    /// invalidate views that do not render elapsed time.
    func isEffectivelyEqualIgnoringCurrentTime(to other: NowPlayingPresentation) -> Bool {
        source == other.source &&
            title == other.title &&
            isBuffering == other.isBuffering &&
            artist == other.artist &&
            album == other.album &&
            artworkDataChecksum == other.artworkDataChecksum &&
            musicEnrichment?.record.updatedAt == other.musicEnrichment?.record.updatedAt &&
            musicEnrichment?.record.query.key == other.musicEnrichment?.record.query.key &&
            externalMusicAttributes == other.externalMusicAttributes &&
            metadataSources == other.metadataSources &&
            localPlaybackOrderMode == other.localPlaybackOrderMode &&
            artworkIdentity == other.artworkIdentity &&
            localArtworkSourceKey == other.localArtworkSourceKey &&
            localArtworkFileURL == other.localArtworkFileURL &&
            localMotionArtwork == other.localMotionArtwork &&
            localTallMotionArtwork == other.localTallMotionArtwork &&
            localLyricsTimeOffsetMs == other.localLyricsTimeOffsetMs &&
            localAudioProperties == other.localAudioProperties &&
            artworkCleared == other.artworkCleared &&
            lyricsCleared == other.lyricsCleared &&
            artworkDisplayTrackID == other.artworkDisplayTrackID &&
            isArtworkLoading == other.isArtworkLoading &&
            duration == other.duration &&
            audioOutputDelay == other.audioOutputDelay &&
            isPlaying == other.isPlaying &&
            volume == other.volume &&
            lyricsIdentity == other.lyricsIdentity &&
            lyricsText == other.lyricsText &&
            lyricsIsPlaying == other.lyricsIsPlaying &&
            lyricsCurrentTimeOverride == other.lyricsCurrentTimeOverride &&
            externalLyricsDelay == other.externalLyricsDelay &&
            effectiveLyricsIsPlaying == other.effectiveLyricsIsPlaying &&
            appleMusicPlaybackMode == other.appleMusicPlaybackMode &&
            externalStableKey == other.externalStableKey &&
            externalRawTitle == other.externalRawTitle &&
            externalRawArtist == other.externalRawArtist &&
            externalRawAlbum == other.externalRawAlbum &&
            externalEffectiveTitle == other.externalEffectiveTitle &&
            externalEffectiveArtist == other.externalEffectiveArtist &&
            externalEffectiveAlbum == other.externalEffectiveAlbum &&
            externalUsesOverride == other.externalUsesOverride &&
            externalMatchConfidence == other.externalMatchConfidence &&
            externalLyricsStatusMessage == other.externalLyricsStatusMessage &&
            externalConnectionState == other.externalConnectionState &&
            externalLyricsTimeOffsetMs == other.externalLyricsTimeOffsetMs &&
            isControlEnabled == other.isControlEnabled &&
            isSeekEnabled == other.isSeekEnabled &&
            isVolumeControlEnabled == other.isVolumeControlEnabled &&
            isPlaybackModeControlEnabled == other.isPlaybackModeControlEnabled &&
            emptyTitleKey == other.emptyTitleKey
    }
}
