//
//  AnimatedMediaControlButtons.swift
//  myPlayer2
//
//  Muci owns skin geometry and colors. MelismaControls owns interaction,
//  the default springs, the play/pause handoff and the three-arrow skip relay.
//

import Foundation
import MelismaControls
import MotionKit
import MuciModels
import SwiftUI

extension ControlMetrics {
    /// Geometry for the author-configurable symbol buttons whose single
    /// `fontSize` used to drive an SF Symbol (or a glass circle's icon). The
    /// hit target keeps their 32 pt minimum; the skip stage follows the Kit's
    /// default play-to-skip ratio because one relay arrow fills about a third
    /// of its stage.
    public static func symbolButton(fontSize: CGFloat, hitSize: CGFloat? = nil) -> ControlMetrics {
        let symbol = max(1, fontSize)
        return ControlMetrics(
            hitSize: max(1, hitSize ?? max(32, symbol)),
            playSymbolSize: symbol,
            skipSymbolSize: symbol * 1.75
        )
    }
}

public struct AnimatedMediaControlButton: View {
    public enum Kind {
        case playPause(isPlaying: Bool)
        case skip(SkipDirection)
    }

    let kind: Kind
    let enabled: Bool
    let metrics: ControlMetrics
    let color: Color
    let disabledColor: Color
    var blendMode: BlendMode = .normal
    var pressHighlight: Bool = false
    let action: () -> Void

    @Environment(\.motionPolicy) private var policy
    @Environment(\.isEnabled) private var environmentEnabled

    public init(
        kind: Kind,
        enabled: Bool,
        metrics: ControlMetrics,
        color: Color,
        disabledColor: Color,
        blendMode: BlendMode = .normal,
        pressHighlight: Bool = false,
        action: @escaping () -> Void
    ) {
        self.kind = kind
        self.enabled = enabled
        self.metrics = metrics
        self.color = color
        self.disabledColor = disabledColor
        self.blendMode = blendMode
        self.pressHighlight = pressHighlight
        self.action = action
    }

    private static let labels = ControlAccessibilityLabels(
        play: NSLocalizedString("menu.play", value: "Play", comment: "Play"),
        pause: NSLocalizedString("menu.pause", value: "Pause", comment: "Pause"),
        previous: NSLocalizedString("menu.previous_track", value: "Previous Track", comment: "Previous track"),
        next: NSLocalizedString("menu.next_track", value: "Next Track", comment: "Next track")
    )

    static func configuration(
        metrics: ControlMetrics,
        color: Color,
        disabledColor: Color,
        blendMode: ControlBlendMode,
        showsPressHighlight: Bool = false
    ) -> ControlConfiguration {
        ControlConfiguration(
            metrics: metrics,
            style: ControlStyle(
                tintColor: ControlColor(color),
                disabledColor: ControlColor(disabledColor),
                blendMode: blendMode,
                showsPressHighlight: showsPressHighlight
            ),
            accessibilityLabels: labels
        )
    }

    public var body: some View {
        let blend = mapControlBlendMode(blendMode)
        let configuration = Self.configuration(
            metrics: metrics,
            color: color,
            disabledColor: disabledColor,
            blendMode: blend ?? .normal,
            showsPressHighlight: pressHighlight
        )
        if blend == nil {
            // SwiftUI-only blend modes are a skin contract too.
            control(configuration).blendMode(enabled && environmentEnabled ? blendMode : .normal)
        } else {
            control(configuration)
        }
    }

    @ViewBuilder
    private func control(_ configuration: ControlConfiguration) -> some View {
        if policy == .disabled {
            // 1.0's reduced mode still animates a crossfade and press springs.
            // Use the same glyph as an inert label; only the plain button
            // accepts pointer/VoiceOver actions. No second animation driver.
            Button(action: action) {
                symbol(configuration)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!enabled)
            .accessibilityLabel(Text(verbatim: label(configuration.accessibilityLabels)))
            .transaction { transaction in
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
        } else {
            symbol(configuration)
        }
    }

    @ViewBuilder
    private func symbol(_ configuration: ControlConfiguration) -> some View {
        switch kind {
        case let .playPause(isPlaying):
            MelismaControls.PlayPauseButton(
                isPlaying: isPlaying, isEnabled: enabled, configuration: configuration, action: action
            )
        case let .skip(direction):
            MelismaControls.SkipButton(
                direction: direction, isEnabled: enabled, configuration: configuration, action: action
            )
        }
    }

    private func label(_ labels: ControlAccessibilityLabels) -> String {
        switch kind {
        case let .playPause(isPlaying): return isPlaying ? labels.pause : labels.play
        case let .skip(direction): return direction == .previous ? labels.previous : labels.next
        }
    }
}

/// Maps SwiftUI `BlendMode` to `ControlBlendMode`; returns `nil` for modes outside
/// `ControlBlendMode` (such as `.destinationOut`) so the SwiftUI wrapper can apply them.
private func mapControlBlendMode(_ mode: BlendMode) -> ControlBlendMode? {
    switch mode {
    case .normal: return .normal
    case .plusLighter: return .plusLighter
    case .plusDarker: return .plusDarker
    case .multiply: return .multiply
    case .screen: return .screen
    case .overlay: return .overlay
    case .darken: return .darken
    case .lighten: return .lighten
    case .colorDodge: return .colorDodge
    case .colorBurn: return .colorBurn
    case .softLight: return .softLight
    case .hardLight: return .hardLight
    case .difference: return .difference
    case .exclusion: return .exclusion
    case .hue: return .hue
    case .saturation: return .saturation
    case .color: return .color
    case .luminosity: return .luminosity
    default: return nil
    }
}
