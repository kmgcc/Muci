import MelismaKit
import MelismaModel
import SwiftUI

/// Read the same playback state used by the App, inside a custom control leaf.
struct SkinPlaybackReader<Content: View>: View {
    @Environment(PlaybackCoordinator.self) private var playback
    let content: (NowPlayingPresentation) -> Content
    init(@ViewBuilder content: @escaping (NowPlayingPresentation) -> Content) { self.content = content }
    var body: some View { content(playback.presentation) }
}

struct SkinLyricsData {
    let revision: UInt64
    let document: LyricsDocument?
    /// Processed line/word ranges include the App's timing adjustments.
    let cues: SkinLyricsCueSheet?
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
    private struct ReadKey: Equatable {
        let ttml: String
        let timing: LyricsConfiguration.TimingBehavior
        let role: LyricsSurfaceRole
        let duration: Double
    }

    private struct ReadResult {
        let key: ReadKey
        let document: LyricsDocument?
        let cues: SkinLyricsCueSheet?
    }
    @State private var loaded: ReadResult?
    var body: some View {
        let manager = NativeLyricsSurfaceManager.shared
        let role: LyricsSurfaceRole = surface == .window ? .main : .fullscreen
        let revision = manager.documentPublication.revision
        let config = manager.configurationForConsumers(role: role)
        let duration = manager.currentMediaDuration ?? playback.stablePresentation.duration
        let key = ReadKey(ttml: manager.currentTTML, timing: config.behavior.timing, role: role,
                          duration: duration.isFinite && duration > 0 ? duration : 0)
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
                    configuration: config, originalTTML: manager.currentTTML
                ))
            } else {
                Color.clear
            }
        }
        .task(id: key) {
            guard !key.ttml.isEmpty else { loaded = nil; return }
            guard loaded?.key != key, key.ttml == manager.currentTTML else { return }
            guard let document = await manager.documentForConsumers() else {
                guard !Task.isCancelled, key.ttml == manager.currentTTML else { return }
                loaded = ReadResult(key: key, document: nil, cues: nil)
                return
            }
            let cues = await SkinLyricsCueSheet.make(document: document, configuration: config, mediaDuration: key.duration)
            guard !Task.isCancelled, key.ttml == manager.currentTTML else { return }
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
