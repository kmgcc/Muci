import MelismaControls
import SwiftUI

/// Shared transport presentation. Each surface supplies its own geometry and colors.
public struct PlaybackTransportControls: View {
    let isPlaying: Bool
    let isEnabled: Bool
    let hasTrack: Bool
    let metrics: ControlMetrics
    let color: Color
    let disabledColor: Color
    var blendMode: BlendMode = .normal
    var spacing: CGFloat = 12
    let previous: () -> Void
    let playPause: () -> Void
    let next: () -> Void

    public init(
        isPlaying: Bool,
        isEnabled: Bool,
        hasTrack: Bool,
        metrics: ControlMetrics,
        color: Color,
        disabledColor: Color,
        blendMode: BlendMode = .normal,
        spacing: CGFloat = 12,
        previous: @escaping () -> Void,
        playPause: @escaping () -> Void,
        next: @escaping () -> Void
    ) {
        self.isPlaying = isPlaying
        self.isEnabled = isEnabled
        self.hasTrack = hasTrack
        self.metrics = metrics
        self.color = color
        self.disabledColor = disabledColor
        self.blendMode = blendMode
        self.spacing = spacing
        self.previous = previous
        self.playPause = playPause
        self.next = next
    }

    public var body: some View {
        HStack(spacing: spacing) {
            AnimatedMediaControlButton(
                kind: .skip(.previous),
                enabled: isEnabled && hasTrack,
                metrics: metrics,
                color: color,
                disabledColor: disabledColor,
                blendMode: blendMode,
                action: previous
            )
            AnimatedMediaControlButton(
                kind: .playPause(isPlaying: isPlaying),
                enabled: isEnabled,
                metrics: metrics,
                color: color,
                disabledColor: disabledColor,
                blendMode: blendMode,
                action: playPause
            )
            AnimatedMediaControlButton(
                kind: .skip(.next),
                enabled: isEnabled && hasTrack,
                metrics: metrics,
                color: color,
                disabledColor: disabledColor,
                blendMode: blendMode,
                action: next
            )
        }
    }
}
