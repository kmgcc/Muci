import MelismaKit
import MelismaModel
import MuciAudio
import MuciLyrics
import MuciModels
import MuciPlayer
import SwiftUI

/// Read the same playback state used by the App, inside a custom control leaf.
struct SkinPlaybackReader<Content: View>: View {
    @Environment(PlaybackCoordinator.self) private var playback
    let content: (NowPlayingPresentation) -> Content
    init(@ViewBuilder content: @escaping (NowPlayingPresentation) -> Content) { self.content = content }
    var body: some View { content(playback.presentation) }
}

/// The decoder is keyed by TTML, not by document equality: authored times
/// may contain NaN. A new palette, playback tick or seek needs no new sheet.
public nonisolated struct SkinLyricsCueInput: Equatable, Sendable {
    let ttml: String
    let trackID: UUID?
    let configuration: LyricsConfiguration
    let mediaDuration: Double?

    public init(ttml: String, configuration: LyricsConfiguration, mediaDuration: Double?,
         ownsLead: Bool = false, trackID: UUID? = nil) {
        self.ttml = ttml
        self.trackID = trackID
        var config = configuration
        // Zero leadIn still allows an adaptive entrance. 字潮 owns the entire lead.
        if ownsLead { config.behavior.timing.isLeadInEnabled = false }
        self.configuration = config
        self.mediaDuration = mediaDuration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.trackID == rhs.trackID && lhs.ttml == rhs.ttml && lhs.mediaDuration == rhs.mediaDuration
            && lhs.configuration.behavior.timing == rhs.configuration.behavior.timing
            && lhs.configuration.behavior.outro == rhs.configuration.behavior.outro
    }

    @concurrent public func prepare(_ document: LyricsDocument?) async -> LyricsCueSheet? {
        guard let document, !Task.isCancelled else { return nil }
        return LyricsCueSheet(document: document, configuration: configuration, mediaDuration: mediaDuration)
    }
}

extension LyricsConfiguration.TimingBehavior {
    /// Convert prepared media seconds back into the scene's document clock.
    /// Use the same ±20 s limit for legacy skin overrides as the renderer.
    public nonisolated var skinTrackOffset: Double { trackOffset.isFinite ? min(20, max(-20, trackOffset)) : 0 }
}

struct SkinLyricsData {
    let revision: UInt64
    let document: LyricsDocument?
    /// Processed line/word ranges include the App's timing adjustments.
    let cues: LyricsCueSheet?
    var timedGroups: [LyricGroup]? { cues?.groups }
    let currentTime: Double
    let isPlaying: Bool
    let configuration: LyricsConfiguration
    let originalTTML: String
    var rawDocumentTime: Double { currentTime - configuration.behavior.timing.skinTrackOffset }
}

/// Read the lyric owner's shared document, even without a native lyrics component.
/// This reader never mounts a second lyric view or starts its display loop.
struct SkinLyricsReader<Content: View>: View {
    @Environment(PlaybackCoordinator.self) private var playback
    @Environment(\.skinSceneSurface) private var surface
    let content: (SkinLyricsData) -> Content
    init(@ViewBuilder content: @escaping (SkinLyricsData) -> Content) { self.content = content }
    private struct ReadResult {
        let key: SkinLyricsCueInput
        let document: LyricsDocument?
        let cues: LyricsCueSheet?
    }
    @State private var loaded: ReadResult?
    var body: some View {
        let manager = NativeLyricsSurfaceManager.shared
        let role: LyricsSurfaceRole = surface == .window ? .main : .fullscreen
        let revision = manager.documentPublication.revision
        let config = manager.configurationForConsumers(role: role)
        let trackID = playback.stablePresentation.displayTrackID
        let duration = manager.currentMediaDuration ?? playback.stablePresentation.duration
        // A local sidecar may still be loading while the player is on a new track.
        let key = SkinLyricsCueInput(ttml: manager.currentTrackID == trackID ? manager.currentTTML : "",
                                     configuration: config, mediaDuration: duration, trackID: trackID)
        // Publish the document and its cues atomically. A slow decode from the
        // previous track must never impersonate the current track.
        Group {
            if key.ttml.isEmpty || loaded?.key == key {
                content(.init(
                    revision: revision,
                    document: key.ttml.isEmpty ? nil : loaded?.document,
                    cues: key.ttml.isEmpty ? nil : loaded?.cues,
                    currentTime: playback.liveLyricsTime,
                    isPlaying: playback.presentation.effectiveLyricsIsPlaying,
                    configuration: config, originalTTML: key.ttml
                ))
            } else {
                Color.clear
            }
        }
        .task(id: key) {
            guard !key.ttml.isEmpty else { loaded = nil; return }
            guard loaded?.key != key, key.ttml == manager.currentTTML else { return }
            let document = await manager.documentForConsumers()
            guard !Task.isCancelled, key.trackID == manager.currentTrackID,
                  key.ttml == manager.currentTTML else { return }
            let cues = await key.prepare(document)
            guard !Task.isCancelled, key.trackID == manager.currentTrackID,
                  key.ttml == manager.currentTTML else { return }
            loaded = ReadResult(key: key, document: document, cues: cues)
        }
    }
}

/// The envelope/FFT feed is owned by this leaf, not by SkinSceneSnapshot. Local
/// audio uses the existing Hub/provider; external apps do not expose real PCM.
struct SkinAudioReader<Content: View>: View {
    @Environment(LEDMeterServiceProvider.self) private var provider
    @Environment(PlaybackCoordinator.self) private var playback
    @Environment(\.skinSceneIsActive) private var isActive
    @Environment(\.skinSceneSession) private var session
    @State private var cleanupID: UUID?
    @State private var feed = SkinAudioFeed()
    let content: (SkinAudioData) -> Content
    init(@ViewBuilder content: @escaping (SkinAudioData) -> Content) { self.content = content }
    var body: some View {
        content(.init(frame: feed.frame, availability: feed.availability))
            .onAppear {
                cleanupID = session?.registerCleanup { feed.stop() }
                synchronize()
            }
            .onChange(of: isActive) { _, _ in synchronize() }
            .onChange(of: playback.stablePresentation.source) { _, _ in synchronize() }
            .onChange(of: playback.stablePresentation.isPlaying) { _, _ in synchronize() }
            .onChange(of: provider.usesLiveExternalAudio) { _, _ in synchronize() }
            .onDisappear {
                feed.stop()
                if let cleanupID { session?.removeCleanup(cleanupID) }
                cleanupID = nil
            }
    }
    private func synchronize() {
        feed.update(
            provider: provider,
            source: playback.stablePresentation.source,
            active: isActive,
            isPlaying: playback.stablePresentation.isPlaying
        )
    }
}
