import MelismaControls
import MuciInterface
import MuciModels
import MuciPlayer
import SwiftUI

/// Single official controls for authors who compose their own transport layout.
public struct SkinActionButton: View {
    public enum Kind: String, CaseIterable {
        case playPause, previous, next, lyricsToggle, fullscreen, settings, quickPanel
        var isTransport: Bool {
            switch self {
            case .playPause, .previous, .next: true
            case .lyricsToggle, .fullscreen, .settings, .quickPanel: false
            }
        }
        var symbol: String {
            switch self {
            case .playPause: "play.fill"
            case .previous: "backward.end.fill"
            case .next: "forward.end.fill"
            case .lyricsToggle: "quote.bubble"
            case .fullscreen: "arrow.up.left.and.arrow.down.right"
            case .settings: "gearshape"
            case .quickPanel: "paintpalette"
            }
        }
    }
    var reportsControls = true
    let kind: Kind
    let configuration: SkinComponentConfiguration
    @Environment(PlaybackCoordinator.self) private var playback
    @Environment(\.skinSceneSurface) private var surface
    @Environment(\.skinSceneActions) private var actions
    @Environment(\.skinNativeControls) private var native

    public init(reportsControls: Bool = true, kind: Kind, configuration: SkinComponentConfiguration) {
        self.reportsControls = reportsControls
        self.kind = kind
        self.configuration = configuration
    }

    public var body: some View {
        Group {
            if kind.isTransport {
                transportButton
            } else {
                plainButton
            }
        }
        .disabled(disabled)
        .skinControlRegion()
        .skinProvidesControls(reportsControls ? (SkinSceneControl(rawValue: kind.rawValue).map { [$0] } ?? []) : [])
    }

    /// Transport kinds use the same MelismaKit controls as the mini players,
    /// keeping this button's geometry, color and enable rules. The remaining
    /// kinds stay plain symbol buttons.
    @ViewBuilder
    private var transportButton: some View {
        let p = playback.stablePresentation
        let metrics = ControlMetrics.symbolButton(
            fontSize: configuration.number("fontSize", fallback: 20)
        )
        let color = configuration.color(fallback: .primary)
        switch kind {
        case .playPause:
            AnimatedMediaControlButton(
                kind: .playPause(isPlaying: p.isPlaying), enabled: !disabled,
                metrics: metrics, color: color, disabledColor: color, action: actions.playPause
            )
        case .previous:
            AnimatedMediaControlButton(
                kind: .skip(.previous), enabled: !disabled,
                metrics: metrics, color: color, disabledColor: color, action: actions.previous
            )
        case .next:
            AnimatedMediaControlButton(
                kind: .skip(.next), enabled: !disabled,
                metrics: metrics, color: color, disabledColor: color, action: actions.next
            )
        default:
            EmptyView()
        }
    }

    private var plainButton: some View {
        Button(action: invoke) {
            Image(systemName: symbol)
                .font(.system(size: configuration.number("fontSize", fallback: 20), weight: .semibold))
                .foregroundStyle(configuration.color(fallback: .primary))
                .frame(minWidth: 32, minHeight: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var symbol: String {
        if kind == .playPause { return playback.stablePresentation.isPlaying ? "pause.fill" : "play.fill" }
        if kind == .lyricsToggle, native?.presentation.isMotionArtworkFullscreenActive == true { return "rectangle.compress.vertical" }
        if kind == .lyricsToggle, native?.presentation.isShowingLyrics == true { return "quote.bubble.fill" }
        if kind == .fullscreen && surface == .fullscreen { return "arrow.down.right.and.arrow.up.left" }
        return kind.symbol
    }
    private var disabled: Bool {
        switch kind {
        case .playPause: !playback.stablePresentation.isControlEnabled
        case .previous, .next: !playback.stablePresentation.isControlEnabled || !playback.stablePresentation.hasTrack
        default: false
        }
    }
    private var label: LocalizedStringKey {
        switch kind {
        case .playPause: playback.stablePresentation.isPlaying ? "Pause" : "Play"
        case .previous: "Previous Track"
        case .next: "Next Track"
        case .lyricsToggle:
            if native?.presentation.isMotionArtworkFullscreenActive == true {
                "收起动态封面"
            } else {
                native?.presentation.isShowingLyrics == true ? "Hide Lyrics" : "Show Lyrics"
            }
        case .fullscreen: surface == .fullscreen ? "fullscreen.exit" : "全屏播放"
        case .settings: "设置"
        case .quickPanel: "快速外观"
        }
    }
    private func invoke() {
        switch kind {
        case .playPause: actions.playPause()
        case .previous: actions.previous()
        case .next: actions.next()
        case .lyricsToggle:
            if native?.presentation.isMotionArtworkFullscreenActive == true {
                native?.actions.exitMotionArtworkFullscreen()
            } else {
                actions.toggleLyrics()
            }
        case .fullscreen: surface == .fullscreen ? actions.exit() : actions.enterFullscreen()
        case .settings: actions.openSettings()
        case .quickPanel: actions.openQuickPanel()
        }
    }
}
