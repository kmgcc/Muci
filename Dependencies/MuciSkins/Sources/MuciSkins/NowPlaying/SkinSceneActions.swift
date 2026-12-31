import MuciInterface
import MuciModels
import MuciPlayer
import SwiftUI

/// Narrow command adapter. The existing domain services still execute every operation.
public struct SkinSceneActions {
    public var playPause: () -> Void = {}
    public var previous: () -> Void = {}
    public var next: () -> Void = {}
    public var seek: (Double) -> Void = { _ in }
    public var setVolume: @MainActor @Sendable (Double) -> Void = { _ in }
    public var setPlaybackOrder: (PlaybackOrderMode) -> Void = { _ in }
    public var setExternalPlaybackOrder: (AppleMusicPlaybackMode) -> Void = { _ in }
    public var like: () -> Void = {}
    public var toggleQueue: () -> Void = {}
    public var toggleLyrics: () -> Void = {}
    public var enterFullscreen: () -> Void = {}
    public var exit: () -> Void = {}
    public var openSettings: () -> Void = {}
    public var openQuickPanel: () -> Void = {}
    public var reload: () -> Void = {}
    public var restore: () -> Void = {}
    var stop: () -> Void = {}
    var playQueueIndex: (Int) -> Void = { _ in }
    public var openTrackDetail: () -> Void = {}
    var closeTrackDetail: () -> Void = {}
    public var openTrackEdit: () -> Void = {}
    public var openExternalInfo: () -> Void = {}
    public var setParameter: (String, SkinParameterValue) -> Void = { _, _ in }
    var play: () -> Void = {}
    var pause: () -> Void = {}
    var seekAndResume: (Double) -> Void = { _ in }
    var setLikeState: (ManualLikeState) -> Void = { _ in }
    public var toggleDislike: () -> Void = {}
    /// A playlist ID, or nil for a new playlist that receives the current track.
    var addToPlaylist: (UUID?) -> Void = { _ in }
    /// Asks for confirmation before the current track leaves the library.
    public var deleteTrack: () -> Void = {}
    public var openMusicInfo: () -> Void = {}
    var showArtist: () -> Void = {}
    var showAlbum: () -> Void = {}
    /// A device UID, or nil to follow the system output.
    public var selectOutput: (String?) -> Void = { _ in }
    /// Views the cover video on its own; nil when the track has none or it is already showing.
    public var viewMotionArtwork: (() -> Void)?

    public init(
        playPause: @escaping () -> Void = {},
        previous: @escaping () -> Void = {},
        next: @escaping () -> Void = {},
        seek: @escaping (Double) -> Void = { _ in },
        setVolume: @escaping @MainActor @Sendable (Double) -> Void = { _ in },
        setPlaybackOrder: @escaping (PlaybackOrderMode) -> Void = { _ in },
        setExternalPlaybackOrder: @escaping (AppleMusicPlaybackMode) -> Void = { _ in },
        like: @escaping () -> Void = {},
        toggleQueue: @escaping () -> Void = {},
        toggleLyrics: @escaping () -> Void = {},
        enterFullscreen: @escaping () -> Void = {},
        exit: @escaping () -> Void = {},
        openSettings: @escaping () -> Void = {},
        openQuickPanel: @escaping () -> Void = {},
        reload: @escaping () -> Void = {},
        restore: @escaping () -> Void = {},
        stop: @escaping () -> Void = {},
        playQueueIndex: @escaping (Int) -> Void = { _ in },
        openTrackDetail: @escaping () -> Void = {},
        closeTrackDetail: @escaping () -> Void = {},
        openTrackEdit: @escaping () -> Void = {},
        openExternalInfo: @escaping () -> Void = {},
        setParameter: @escaping (String, SkinParameterValue) -> Void = { _, _ in },
        play: @escaping () -> Void = {},
        pause: @escaping () -> Void = {},
        seekAndResume: @escaping (Double) -> Void = { _ in },
        setLikeState: @escaping (ManualLikeState) -> Void = { _ in },
        toggleDislike: @escaping () -> Void = {},
        addToPlaylist: @escaping (UUID?) -> Void = { _ in },
        deleteTrack: @escaping () -> Void = {},
        openMusicInfo: @escaping () -> Void = {},
        showArtist: @escaping () -> Void = {},
        showAlbum: @escaping () -> Void = {},
        selectOutput: @escaping (String?) -> Void = { _ in },
        viewMotionArtwork: (() -> Void)? = nil
    ) {
        self.playPause = playPause
        self.previous = previous
        self.next = next
        self.seek = seek
        self.setVolume = setVolume
        self.setPlaybackOrder = setPlaybackOrder
        self.setExternalPlaybackOrder = setExternalPlaybackOrder
        self.like = like
        self.toggleQueue = toggleQueue
        self.toggleLyrics = toggleLyrics
        self.enterFullscreen = enterFullscreen
        self.exit = exit
        self.openSettings = openSettings
        self.openQuickPanel = openQuickPanel
        self.reload = reload
        self.restore = restore
        self.stop = stop
        self.playQueueIndex = playQueueIndex
        self.openTrackDetail = openTrackDetail
        self.closeTrackDetail = closeTrackDetail
        self.openTrackEdit = openTrackEdit
        self.openExternalInfo = openExternalInfo
        self.setParameter = setParameter
        self.play = play
        self.pause = pause
        self.seekAndResume = seekAndResume
        self.setLikeState = setLikeState
        self.toggleDislike = toggleDislike
        self.addToPlaylist = addToPlaylist
        self.deleteTrack = deleteTrack
        self.openMusicInfo = openMusicInfo
        self.showArtist = showArtist
        self.showAlbum = showAlbum
        self.selectOutput = selectOutput
        self.viewMotionArtwork = viewMotionArtwork
    }
}

/// Host overlays a scene reads as `host.*`: the Quick Panel, and a track detail the scene draws.
public struct SkinSceneHostOverlays: Equatable {
    public var quickPanelVisible = false
    /// Set only for a skin with `presentation.trackDetail: scene`.
    public var detailVisible = false
    var detail: [String: String] = [:]

    init() {}

    public init(quickPanelVisible: Bool, track: Track?, detail: TrackDetailContent?) {
        self.quickPanelVisible = quickPanelVisible
        guard let track, let detail else { return }
        detailVisible = true
        self.detail = [
            "title": track.title, "artist": track.artist, "album": track.album,
            "heading": detail.subtitle, "note": detail.attributionNote ?? "", "text": detail.text,
        ]
    }

    public var detailValue: SkinValue { .record(detail.mapValues(SkinValue.text)) }
}

extension EnvironmentValues {
    @Entry public var skinSceneHostOverlays = SkinSceneHostOverlays()
    @Entry public var skinSceneActions = SkinSceneActions()
    @Entry public var skinSceneSurface = SkinSurface.window
    @Entry public var skinSceneFullscreenHost = SkinContext.FullscreenHostMode.none
    @Entry public var skinSceneLyricsRenderingEnabled = false
    @Entry public var skinSceneLyricsVisible = true
    /// The scene node's evaluated `visible` value. A node kept mounted by a
    /// transition gives visibility to that transition instead of fading its
    /// own content out before the transition can run.
    @Entry public var skinSceneNodeHidden = false
    @Entry public var skinSceneSession: SkinSession?
    @Entry public var skinSceneIsActive = true
    @Entry public var skinPackageResources: URL?
    @Entry public var skinSceneData: SkinSceneData?
    /// The scene behind the controls is read for their colours.
    @Entry public var publishesSkinBackdrop = false
    /// `nil` where the App shows no controls of its own.
    @Entry public var skinLyricsButton: SkinLyricsButton?
    @Entry public var skinPackageFonts: [String] = []
}

public struct SkinTransportComponent: View {
    let configuration: SkinComponentConfiguration
    @Environment(PlaybackCoordinator.self) private var playbackCoordinator
    @Environment(\.skinSceneActions) private var actions

    public init(configuration: SkinComponentConfiguration) {
        self.configuration = configuration
    }

    public var body: some View {
        let presentation = playbackCoordinator.stablePresentation
        PlaybackTransportControls(
            isPlaying: presentation.isPlaying, isEnabled: presentation.isControlEnabled,
            hasTrack: presentation.hasTrack, metrics: configuration.mediaControlMetrics(navigation: false),
            color: configuration.color(fallback: .primary), disabledColor: configuration.color("disabledColor", fallback: .secondary),
            blendMode: SkinNodeStyle.blendMode(configuration.text("blendMode", fallback: "normal")),
            spacing: configuration.number("spacing", fallback: 14),
            previous: actions.previous, playPause: actions.playPause, next: actions.next
        )
    }
}

public struct SkinProgressComponent: View {
    @Environment(PlaybackCoordinator.self) private var playbackCoordinator
    @Environment(\.skinSceneActions) private var actions
    @State private var isDragging = false
    @State private var value: Double = 0

    public init() {}

    public var body: some View {
        let presentation = playbackCoordinator.presentation
        let progress = playbackCoordinator.playbackProgress.currentTime
        Slider(value: Binding(
            get: { isDragging ? value : progress },
            set: { value = $0 }
        ), in: 0...max(1, presentation.duration)) { editing in
            if editing { value = progress }
            else { actions.seek(value) }
            isDragging = editing
        }
        .disabled(!presentation.isSeekEnabled)
    }
}
