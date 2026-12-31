//
//  FullscreenMiniPlayerLayout.swift
//  kmgccc_player
//
//  Sizes, sections and glass of the fullscreen mini player.
//

import SwiftUI

struct FullscreenControlsGlassStyle {
    let colorScheme: ColorScheme
    let accentColor: Color?
    let materialStyle: LiquidGlassPillMaterialStyle
}

/// Shared content metrics for the fullscreen Mini Player. The outer pill owns
/// the animated container width; every section except progress has a stable
/// footprint, so progress is the single continuous compression/expansion zone.
/// Keeping these values in one type lets geometry self-checks detect future
/// changes that would make the content wider than an expanded pill.
nonisolated struct FullscreenMiniPlayerLayoutMetrics: Equatable, Sendable {
    let scale: CGFloat

    var trackInfoWidth: CGFloat { 196 * scale }
    var controlsWidth: CGFloat { 174 * scale }
    var playbackModeExpandedWidth: CGFloat { 178 * scale }
    var externalPlaybackModeExpandedWidth: CGFloat { 160 * scale }
    var playbackModeCollapsedWidth: CGFloat { 56 * scale }
    var preferredProgressAreaWidth: CGFloat { 320 * scale }
    var minimumProgressAreaWidth: CGFloat { 104 * scale }
    var sectionSpacing: CGFloat { 18 * scale }
    var horizontalPadding: CGFloat { 20 * scale }

    var maximumPlaybackModeWidth: CGFloat {
        max(playbackModeExpandedWidth, externalPlaybackModeExpandedWidth)
    }

    var minimumExpandedContainerWidth: CGFloat {
        trackInfoWidth + controlsWidth + maximumPlaybackModeWidth + minimumProgressAreaWidth
            + sectionSpacing * 3 + horizontalPadding * 2
    }

    func availableProgressAreaWidth(
        containerWidth: CGFloat,
        playbackModeWidth: CGFloat
    ) -> CGFloat {
        max(
            0,
            containerWidth
                - horizontalPadding * 2
                - sectionSpacing * 3
                - trackInfoWidth
                - controlsWidth
                - playbackModeWidth
        )
    }

    /// Fixed width of one section; progress is the flexible remainder and reports zero.
    func fixedWidth(of section: FullscreenMiniPlayerSections, playbackModeWidth: CGFloat) -> CGFloat {
        switch section {
        case .trackInfo: trackInfoWidth
        case .transport: controlsWidth
        case .playbackMode: max(0, playbackModeWidth)
        default: 0
        }
    }

    /// The narrowest pill that still holds the given sections at their full size.
    func containerWidth(for sections: FullscreenMiniPlayerSections) -> CGFloat {
        let visible = FullscreenMiniPlayerSections.order.filter { sections.contains($0) }
        let fixed = visible.reduce(0) { $0 + fixedWidth(of: $1, playbackModeWidth: maximumPlaybackModeWidth) }
        let progress = sections.contains(.progress) ? minimumProgressAreaWidth : 0
        return fixed + progress + sectionSpacing * CGFloat(max(0, visible.count - 1)) + horizontalPadding * 2
    }
}

/// The pill's sections in reading order.
nonisolated struct FullscreenMiniPlayerSections: OptionSet, Hashable, Sendable {
    let rawValue: Int
    static let trackInfo = Self(rawValue: 1 << 0)
    static let transport = Self(rawValue: 1 << 1)
    static let playbackMode = Self(rawValue: 1 << 2)
    static let progress = Self(rawValue: 1 << 3)
    static let all: Self = [.trackInfo, .transport, .playbackMode, .progress]
    static let order: [Self] = [.trackInfo, .transport, .playbackMode, .progress]
}
