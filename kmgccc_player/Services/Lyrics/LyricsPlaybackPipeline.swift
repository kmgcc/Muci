//
//  LyricsPlaybackPipeline.swift
//  myPlayer2
//
//  Stable playback-to-lyrics state pipeline.
//

import Foundation

@MainActor
final class LyricsPlaybackPipeline {
    private struct ContentState: Equatable {
        let source: PlaybackSource
        let trackID: UUID?
        let lyricsIdentity: String?
        let presentationLyricsText: String?
        let trackTTMLText: String?
        let trackLyricsText: String?
        let ttmlFileName: String?
        let lyricsFileName: String?
        let externalStableKey: String?
        let externalStatusMessage: String?
    }

    private weak var lyricsVM: LyricsViewModel?
    private weak var playbackCoordinator: PlaybackCoordinator?

    private var lastContentState: ContentState?
    private var lastHadTrack = false
    private var lastIsPlaying: Bool?
    private var lastTransportIsPlaying: Bool?
    private var lastSyncedTime: Double?
    private var lastReplayTime: Double?
    private var lastExternalLyricsDelay: Double = 0
    private var lastSeekRevision: Int?

    init(
        lyricsVM: LyricsViewModel,
        playbackCoordinator: PlaybackCoordinator
    ) {
        self.lyricsVM = lyricsVM
        self.playbackCoordinator = playbackCoordinator
    }

    func start() {
        playbackCoordinator?.onPresentationChanged = { [weak self] oldPresentation, newPresentation in
            self?.handlePresentationChanged(
                from: oldPresentation,
                to: newPresentation,
                reason: "presentation changed"
            )
        }
        lastSeekRevision = playbackCoordinator?.lyricsSeekRevision
        refreshCurrent(reason: "pipeline start", forceLyricsReload: true)
    }

    func refreshCurrent(reason: String, forceLyricsReload: Bool = false) {
        guard let presentation = playbackCoordinator?.presentation else { return }
        applyPresentation(
            presentation,
            reason: reason,
            forceLyricsReload: forceLyricsReload
        )
    }

    private func handlePresentationChanged(
        from oldPresentation: NowPlayingPresentation,
        to newPresentation: NowPlayingPresentation,
        reason: String
    ) {
        let oldContentState = contentState(for: oldPresentation)
        let newContentState = contentState(for: newPresentation)
        let contentChanged = lastContentState != newContentState || oldContentState != newContentState
        let trackAppeared = !lastHadTrack && newPresentation.hasTrack

        if contentChanged || trackAppeared {
            applyPresentation(
                newPresentation,
                reason: reason,
                forceLyricsReload: true
            )
            // A source switch is a new authoritative timeline even when it maps
            // to the same display track. A paused surface keeps its old frozen
            // position through applyTrack, so reconcile the new source's time
            // explicitly.
            if oldContentState.source != newContentState.source,
               !newPresentation.effectiveLyricsIsPlaying {
                lyricsVM?.syncTime(newPresentation.lyricsCurrentTime, force: true)
            }
            return
        }

        syncPlaybackState(newPresentation)
        remember(presentation: newPresentation, contentState: newContentState)
    }

    private func applyPresentation(
        _ presentation: NowPlayingPresentation,
        reason: String,
        forceLyricsReload: Bool
    ) {
        guard let lyricsVM else { return }
        let contentState = contentState(for: presentation)

        switch presentation.source {
        case .local:
            lyricsVM.ensureLyricsLoaded(
                track: presentation.localTrack,
                currentTime: presentation.lyricsCurrentTime,
                isPlaying: presentation.effectiveLyricsIsPlaying,
                reason: "pipeline \(reason)",
                forceLyricsReload: forceLyricsReload
            )
        case .appleMusic, .systemNowPlaying:
            lyricsVM.ensureExternalLyricsLoaded(
                presentation: presentation,
                reason: "pipeline \(reason)",
                forceLyricsReload: forceLyricsReload
            )
        }

        remember(presentation: presentation, contentState: contentState)
    }

    /// Progress-only tick. `PlaybackCoordinator` no longer republishes the
    /// whole presentation for elapsed-time changes, so the pipeline is nudged
    /// directly to keep the displayed clock anchored to the transport.
    func syncProgressOnly(_ presentation: NowPlayingPresentation) {
        syncPlaybackState(presentation)
        remember(presentation: presentation, contentState: contentState(for: presentation))
    }

    private func syncPlaybackState(_ presentation: NowPlayingPresentation) {
        guard let lyricsVM else { return }

        // An offset-only change (e.g. user edited the external override) does not
        // alter the lyrics content signature, so it would otherwise be treated as
        // a plain sync and never re-push renderer config. Reconcile the external
        // offset here so offset edits refresh the lyrics config immediately.
        if presentation.source.isExternal {
            lyricsVM.applyExternalLyricsOffset(presentation.externalLyricsTimeOffsetMs ?? 0)
        }

        let currentTime = presentation.lyricsCurrentTime
        let seekRevision = playbackCoordinator?.lyricsSeekRevision
        let explicitSeek = seekRevision != nil && seekRevision != lastSeekRevision
        let delayChanged = presentation.externalLyricsDelay != lastExternalLyricsDelay
        let replayTime = presentation.source.isExternal ? presentation.currentTime : currentTime
        let restarted = !delayChanged
            && (lastReplayTime ?? 0) > 1.0
            && replayTime < 0.2
            && presentation.isPlaying
            && !NativeLyricsSurfaceManager.shared.hasPendingClickSeek
        if restarted {
            // A same-track replay has no content-state change, but it is still
            // a new lyric entrance. Reinstall the document so MelismaKit can
            // start its bottom-to-target spring instead of treating the reset
            // as an immediate seek on the settled stack.
            applyPresentation(
                presentation,
                reason: "playback restarted",
                forceLyricsReload: true
            )
            return
        }
        let isPlaying = presentation.effectiveLyricsIsPlaying
        let rendererBecameReady = lastIsPlaying == false && isPlaying
            && lastTransportIsPlaying == true && presentation.isPlaying
        let surfaceManager = LyricsSurfaceManager.shared
        // A seek may already have anchored the surface at the renderer's
        // starting position. Another forced seek there snaps its row springs.
        let rendererNeedsReanchor = rendererBecameReady
            && abs(surfaceManager.currentPlaybackTime - currentTime) >= 0.01
        // Assert the transport state on every sample instead of only on a
        // transition. Another caller (a scrub preview, a reactivated surface or
        // a stale snapshot) can start the native clock without this pipeline
        // seeing a transition; the paused state then never reaches the surface
        // and the lyrics keep advancing on their own. The call is idempotent.
        lyricsVM.setPlaying(isPlaying)
        // While paused, transport samples may trail a pause fade or arrive
        // late with a later position. They are not seeks: only the transport's
        // seek revision, an offset/delay change, a resumed renderer or the
        // pause-to-play transition may rebase the frozen lyric clock.
        let resumed = lastIsPlaying == false && isPlaying
        let resumedNeedsReanchor = resumed
            && abs(surfaceManager.currentPlaybackTime - currentTime) >= 0.01
        let timeChanged = lastSyncedTime == nil || abs((lastSyncedTime ?? 0) - currentTime) >= 0.01
        let forceTime = explicitSeek || delayChanged || rendererNeedsReanchor || resumedNeedsReanchor
        if forceTime || timeChanged {
            lyricsVM.syncTime(currentTime, force: forceTime)
        }
    }

    private func remember(
        presentation: NowPlayingPresentation,
        contentState: ContentState
    ) {
        // The duration may be corrected independently of a document change.
        // Never update the previous song while the new sidecar is still loading.
        let native = NativeLyricsSurfaceManager.shared
        if presentation.duration > 0, native.currentMediaDuration != presentation.duration {
            native.updateMediaDuration(presentation.duration, for: presentation.displayTrackID)
        }
        lastContentState = contentState
        lastHadTrack = presentation.hasTrack
        lastIsPlaying = presentation.effectiveLyricsIsPlaying
        lastTransportIsPlaying = presentation.isPlaying
        let lyricsTime = presentation.lyricsCurrentTime
        lastSyncedTime = lyricsTime
        lastReplayTime = presentation.source.isExternal ? presentation.currentTime : lyricsTime
        lastExternalLyricsDelay = presentation.externalLyricsDelay
        lastSeekRevision = playbackCoordinator?.lyricsSeekRevision
    }

    private func contentState(for presentation: NowPlayingPresentation) -> ContentState {
        switch presentation.source {
        case .local:
            let track = presentation.localTrack
            return ContentState(
                source: presentation.source,
                trackID: track?.id,
                lyricsIdentity: presentation.lyricsIdentity,
                presentationLyricsText: presentation.lyricsText,
                trackTTMLText: track?.ttmlLyricText,
                trackLyricsText: track?.lyricsText,
                ttmlFileName: track?.ttmlLyricsFileName,
                lyricsFileName: track?.lyricsFileName,
                externalStableKey: nil,
                externalStatusMessage: nil
            )
        case .appleMusic, .systemNowPlaying:
            return ContentState(
                source: presentation.source,
                trackID: nil,
                lyricsIdentity: presentation.lyricsIdentity,
                presentationLyricsText: presentation.lyricsText,
                trackTTMLText: nil,
                trackLyricsText: nil,
                ttmlFileName: nil,
                lyricsFileName: nil,
                externalStableKey: presentation.externalStableKey,
                externalStatusMessage: presentation.externalLyricsStatusMessage
            )
        }
    }
}
