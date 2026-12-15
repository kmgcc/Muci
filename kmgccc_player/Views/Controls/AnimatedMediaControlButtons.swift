//
//  AnimatedMediaControlButtons.swift
//  myPlayer2
//
//  Muci owns skin geometry, colors and motion policy. MelismaControls owns
//  interaction, the play/pause handoff and the three-arrow skip relay.
//

import Foundation
import MelismaControls
import MotionKit
import SwiftUI

struct AnimatedMediaControlMetrics: Equatable, Sendable {
    var hitSize: CGFloat
    var playSymbolSize: CGFloat
    var navSymbolSize: CGFloat

    static let windowMiniPlayer = AnimatedMediaControlMetrics(
        hitSize: 26, playSymbolSize: 18, navSymbolSize: 28
    )

    static func fullscreenMiniPlayer(scale: CGFloat) -> AnimatedMediaControlMetrics {
        AnimatedMediaControlMetrics(
            hitSize: 36 * scale,
            playSymbolSize: 20 * scale,
            navSymbolSize: 35 * scale
        )
    }

    private static let labels = ControlAccessibilityLabels(
        play: NSLocalizedString("menu.play", value: "Play", comment: "Play"),
        pause: NSLocalizedString("menu.pause", value: "Pause", comment: "Pause"),
        previous: NSLocalizedString("menu.previous_track", value: "Previous Track", comment: "Previous track"),
        next: NSLocalizedString("menu.next_track", value: "Next Track", comment: "Next track")
    )

    func configuration(
        color: Color,
        disabledColor: Color,
        blendMode: ControlBlendMode,
        tokens: MotionTokens,
        policy: MotionPolicy
    ) -> ControlConfiguration {
        // SkinMotion already scales the base token. Only scale the fixed relay
        // phase through phaseSpec; re-scaling a token's duration squares speed.
        let press = spring(tokens[.microInteraction])
        let cancel = spring(tokens[.gestureSettle], bounce: 0.16)
        let enter = spring(tokens[.emphasis], bounce: 0.40)
        let relay = spring(tokens.phaseSpec(for: .emphasis, duration: 0.58, bounce: 0.40))
        return ControlConfiguration(
            metrics: ControlMetrics(
                hitSize: hitSize,
                playSymbolSize: playSymbolSize,
                skipSymbolSize: navSymbolSize,
                hitSlop: 8
            ),
            style: ControlStyle(
                tintColor: ControlColor(color),
                disabledColor: ControlColor(disabledColor),
                colorTransitionDuration: policy == .disabled ? 0 : 0.35,
                blendMode: blendMode
            ),
            motion: ControlMotionConfiguration(
                press: press, cancel: cancel,
                symbolExit: press, symbolEnter: enter,
                skipRelease: enter, skipRelay: relay,
                playPausePressScale: 0.48,
                skipPressScale: 0.62,
                pressOpacity: 0.88,
                symbolHandoffDelay: 0.04,
                actionCommitDelay: 0.016,
                // .system observes both SwiftUI and NSWorkspace, including
                // changes while the control is already on screen.
                reduceMotionBehavior: policy == .full ? .system : .forceReduced
            ),
            accessibilityLabels: Self.labels
        )
    }

    private func spring(_ spec: MotionSpec, bounce: Double? = nil) -> ControlSpringParameters {
        switch spec.representation {
        case .perceptual:
            return ControlSpringParameters(duration: spec.duration, bounce: bounce ?? spec.bounce)
        case let .physical(p):
            // Physical MotionKit tokens store duration = 0. Invert the Kit's
            // unit-mass spring mapping rather than collapsing to a 50 ms tap.
            let omega = sqrt(p.stiffness / p.mass)
            guard omega.isFinite, omega > 0 else { return ControlSpringParameters(duration: 2) }
            let ratio = p.damping / (2 * p.mass * omega)
            let bounce = ratio <= 1 ? 1 - ratio : 1 / ratio - 1
            return ControlSpringParameters(duration: 2 * .pi / omega, bounce: bounce)
        }
    }
}

extension AnimatedMediaControlMetrics {
    /// Geometry for the author-configurable symbol buttons whose single
    /// `fontSize` used to drive an SF Symbol (or a glass circle's icon). The
    /// hit target keeps their 32 pt minimum; the skip stage follows the shared
    /// 20:35 play-to-skip ratio because one relay arrow fills about a third
    /// of its stage.
    static func symbolButton(fontSize: CGFloat, hitSize: CGFloat? = nil) -> AnimatedMediaControlMetrics {
        let symbol = max(1, fontSize)
        return AnimatedMediaControlMetrics(
            hitSize: max(1, hitSize ?? max(32, symbol)),
            playSymbolSize: symbol,
            navSymbolSize: symbol * 1.75
        )
    }
}

struct AnimatedMediaControlButton: View {
    enum Kind {
        case playPause(isPlaying: Bool)
        case skip(SkipDirection)
    }

    let kind: Kind
    let enabled: Bool
    let metrics: AnimatedMediaControlMetrics
    let color: Color
    let disabledColor: Color
    var blendMode: BlendMode = .normal
    let action: () -> Void

    @Environment(\.motionTokens) private var tokens
    @Environment(\.motionPolicy) private var policy
    @Environment(\.isEnabled) private var environmentEnabled

    var body: some View {
        let blend = mapControlBlendMode(blendMode)
        let configuration = metrics.configuration(
            color: color, disabledColor: disabledColor, blendMode: blend ?? .normal,
            tokens: tokens, policy: policy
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
