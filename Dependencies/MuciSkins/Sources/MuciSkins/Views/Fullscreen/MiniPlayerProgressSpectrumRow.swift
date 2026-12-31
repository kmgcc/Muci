//
//  MiniPlayerProgressSpectrumRow.swift
//  myPlayer2
//
//  kmgccc_player - Unified progress bar + spectrum row with single hover state
//  Fixes hover fragmentation, state jitter, and hit-testing issues.
//

import Foundation
import MotionKit
import MuciAudio
import MuciColor
import MuciInterface
import SwiftUI

/// Unified row containing progress bar and optional spectrum visualizer.
/// Uses a single hover state source to drive both components' animations.
/// When hovered: spectrum collapses to minimum width + fades out, progress bar expands to fill.
/// When not hovered: spectrum expands to full width + fades in, progress bar contracts to make room.
@MainActor
public struct MiniPlayerProgressSpectrumRow: View {
    let scale: CGFloat
    let visualization: AudioVisualizationKind
    let isPlaying: Bool
    let isSpectrumActive: Bool
    let accentColor: Color?
    let foregroundColor: Color?
    let foregroundProfile: FullscreenMiniPlayerForegroundProfile?
    let enforceBrightForeground: Bool
    let spectrumArtworkColors: [NSColor]
    let spectrumUsesDarkForeground: Bool
    let ledToneVariant: PerceptualToneLadder.LEDToneVariant
    let adaptsWideVisualizationSegments: Bool
    /// Capsules shown when the row is too narrow to grow (or always, when the
    /// row is fixed). Six everywhere except the fullscreen mini player's seven.
    let spectrumBaselineCount: Int
    let usesVisualizationAsCompactProgress: Bool
    let isolatesGeometryAnimation: Bool
    
    // Progress bar state
    let progress: Double
    let duration: Double
    /// Seconds that play without waiting, for songs that are fetched.
    let playable: ClosedRange<Double>?
    let isBuffering: Bool
    let isSeekEnabled: Bool
    let onSeek: (Double) -> Void
    let onDragStart: () -> Void
    let onDragEnd: () -> Void
    let onInteraction: () -> Void
    let onDragStateChanged: (Bool) -> Void
    
    // Layout constants
    private var spectrumExpandedWidth: CGFloat { 100 * scale }
    private var spectrumHeight: CGFloat { 52 * scale }
    private var barHeight: CGFloat { 6 * scale }
    private var timeFontSize: CGFloat { 11.5 * scale }
    private var progressYOffset: CGFloat { 13 * scale }
    private var hPadding: CGFloat { 8 * scale }
    private var timeSpacing: CGFloat { 10 * scale }
    private var compactSpectrumTimeBottomInset: CGFloat { 2 * scale }
    private var compactSpectrumLabelCutoutWidth: CGFloat {
        max(28 * scale, timeFontSize * 3.4)
    }
    private var compactSpectrumLabelCutoutHeight: CGFloat {
        max(18 * scale, timeFontSize + 6 * scale)
    }
    private var compactSpectrumLabelCutoutFeather: CGFloat { 3 * scale }
    // Segment counts beside the progress track. A fixed row (fullscreen) always
    // shows the baseline. An adaptive row (window mini player, scene skins)
    // holds the baseline through its narrow range, then adds one segment per
    // `segmentGrowthStep` of extra row width.
    private static let ledBaselineCount = 5
    private var visualizationBaselineCount: Int {
        visualization == .led ? Self.ledBaselineCount : spectrumBaselineCount
    }
    /// Row width at which an adaptive row starts adding segments.
    private var segmentGrowthStartWidth: CGFloat { 360 * scale }
    /// Extra row width each additional segment costs.
    private var segmentGrowthStep: CGFloat { visualization == .led ? 84 * scale : 60 * scale }
    /// Widest the visualizer may grow; beyond this the segments get too dense
    /// to read and the progress track would lose its drag target.
    private var visualizationMaximumWidth: CGFloat { visualization == .led ? 220 * scale : 300 * scale }
    /// Seek target kept for the progress track when the row is tight.
    private var progressTrackReservedWidth: CGFloat { 58 * scale }
    private var ledDotSize: CGFloat { 10 * scale }
    private var ledSpacing: CGFloat { 6 * scale }
    /// Capsule width. Matches the progress bar's own thickness (`barHeight`), so a
    /// capsule resting at zero height is a circle with exactly the radius of the
    /// bar's rounded ends.
    private var spectrumCapsuleWidth: CGFloat { 6 * scale }
    /// Exact width `count` capsules need.
    private func spectrumIntrinsicWidth(count: Int) -> CGFloat {
        let bars = CGFloat(max(1, count))
        return bars * spectrumCapsuleWidth + (bars - 1) * 4 * scale + 6 * scale
    }
    /// Slot width for `count` segments. Capsules are framed exactly; the LED
    /// keeps its classic slot until its dots need more.
    private func visualizationSlotWidth(count: Int) -> CGFloat {
        switch visualization {
        case .led:
            let dots = CGFloat(max(1, count))
            return max(spectrumExpandedWidth, dots * ledDotSize + (dots - 1) * ledSpacing)
        case .spectrum, .off:
            return spectrumIntrinsicWidth(count: count)
        }
    }

    /// Unified hover state for the entire row
    @State private var isRowHovered = false
    @State private var isProgressDragging = false
    /// Follows `isBuffering` once it has lasted long enough to be noticed.
    @State private var showsBuffering = false
    @Environment(\.motionTokens) private var motionTokens
    @Environment(\.motionPolicy) private var configuredMotionPolicy
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    public init(
        scale: CGFloat,
        visualization: AudioVisualizationKind,
        isPlaying: Bool,
        isSpectrumActive: Bool = true,
        accentColor: Color?,
        foregroundColor: Color? = nil,
        foregroundProfile: FullscreenMiniPlayerForegroundProfile? = nil,
        enforceBrightForeground: Bool = true,
        spectrumArtworkColors: [NSColor] = [],
        spectrumUsesDarkForeground: Bool = false,
        ledToneVariant: PerceptualToneLadder.LEDToneVariant = .retuned,
        adaptsWideVisualizationSegments: Bool = false,
        spectrumBaselineCount: Int = TunedSpectrumEngine.baselineBandCount,
        usesVisualizationAsCompactProgress: Bool = false,
        isolatesGeometryAnimation: Bool = true,
        progress: Double,
        duration: Double,
        playable: ClosedRange<Double>? = nil,
        isBuffering: Bool = false,
        isSeekEnabled: Bool = true,
        onSeek: @escaping (Double) -> Void,
        onDragStart: @escaping () -> Void,
        onDragEnd: @escaping () -> Void,
        onInteraction: @escaping () -> Void = {},
        onDragStateChanged: @escaping (Bool) -> Void = { _ in }
    ) {
        self.scale = scale
        self.visualization = visualization
        self.isPlaying = isPlaying
        self.isSpectrumActive = isSpectrumActive
        self.accentColor = accentColor
        self.foregroundColor = foregroundColor
        self.foregroundProfile = foregroundProfile
        self.enforceBrightForeground = enforceBrightForeground
        self.spectrumArtworkColors = spectrumArtworkColors
        self.spectrumUsesDarkForeground = spectrumUsesDarkForeground
        self.ledToneVariant = ledToneVariant
        self.adaptsWideVisualizationSegments = adaptsWideVisualizationSegments
        self.spectrumBaselineCount = max(1, spectrumBaselineCount)
        self.usesVisualizationAsCompactProgress = usesVisualizationAsCompactProgress
        self.isolatesGeometryAnimation = isolatesGeometryAnimation
        self.progress = progress
        self.duration = duration
        self.playable = playable
        self.isBuffering = isBuffering
        self.isSeekEnabled = isSeekEnabled
        self.onSeek = onSeek
        self.onDragStart = onDragStart
        self.onDragEnd = onDragEnd
        self.onInteraction = onInteraction
        self.onDragStateChanged = onDragStateChanged
    }
    
    public var body: some View {
        MiniPlayerInterpolatedContent(
            isRowHovered || showsBuffering ? 1 : 0,
            isolatesGeometryAnimation: isolatesGeometryAnimation
        ) { revealProgress in
            GeometryReader { geometry in
                if usesVisualizationAsCompactProgress,
                   visualization != .off,
                   geometry.size.width < 170 {
                    compactVisualizationProgress(size: geometry.size, revealProgress: revealProgress)
                } else {
                    HStack(alignment: .center, spacing: 2 * scale) {
                        progressBarSection(revealProgress: revealProgress)

                        if visualization != .off {
                            visualizationSection(
                                availableWidth: geometry.size.width,
                                availableHeight: geometry.size.height,
                                revealProgress: revealProgress
                            )
                        }
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height, alignment: .center)
                }
            }
        }
        .frame(maxHeight: .infinity)
        .clipped()
        // CRITICAL: Single hover handler for the entire row
        .onHover { hovering in
            FullscreenBottomControlsAnimationPolicy.animateGeometry(
                with: configuredMotionPolicy.resolving(accessibilityReduceMotion: reduceMotion)
                    .animation(for: motionTokens.miniPlayerControl)
            ) {
                isRowHovered = hovering
            }
            if hovering {
                onInteraction()
            }
        }
        .task(id: isBuffering) {
            if isBuffering {
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
            }
            guard showsBuffering != isBuffering else { return }
            FullscreenBottomControlsAnimationPolicy.animateGeometry(
                with: configuredMotionPolicy.resolving(accessibilityReduceMotion: reduceMotion)
                    .animation(for: motionTokens.miniPlayerControl)
            ) {
                showsBuffering = isBuffering
            }
        }
        .onDisappear {
            isRowHovered = false
            if isProgressDragging {
                isProgressDragging = false
                onDragStateChanged(false)
            }
        }
    }
    
    // MARK: - Progress Bar Section
    
    private func progressBarSection(revealProgress: CGFloat) -> some View {
        ZStack {
            // The actual progress bar
            GeometryReader { geometry in
                let filledWidth = progressWidth(in: geometry.size.width)
                
                ZStack(alignment: .leading) {
                    // Track - full width capsule
                    Capsule()
                        .fill(progressTrackColor)
                        .isolatesFullscreenBottomControlRenderingFromGeometryAnimation()
                        .frame(height: barHeight)
                    
                    // What has arrived, between the track and the progress
                    if let playable, duration > 0 {
                        let from = max(0, min(1, playable.lowerBound / duration))
                        let to = max(from, min(1, playable.upperBound / duration))
                        Capsule()
                            .fill(progressTrackColor)
                            .isolatesFullscreenBottomControlRenderingFromGeometryAnimation()
                            .frame(height: barHeight)
                            .mask(alignment: .leading) {
                                Rectangle()
                                    .frame(width: geometry.size.width * (to - from))
                                    .offset(x: geometry.size.width * from)
                            }
                    }

                    // Fill - always a full capsule, masked to filled width
                    Capsule()
                        .fill(progressFillColor)
                        .isolatesFullscreenBottomControlRenderingFromGeometryAnimation()
                        .frame(height: barHeight)
                        .mask(
                            Rectangle()
                                .frame(width: max(barHeight, filledWidth))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        )
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                .padding(.horizontal, 2 * scale)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard isSeekEnabled else { return }
                            onInteraction()
                            if !isProgressDragging {
                                isProgressDragging = true
                                onDragStart()
                            }
                            onDragStateChanged(true)
                            let progress = max(0, min(1, value.location.x / geometry.size.width))
                            onSeek(progress * duration)
                        }
                        .onEnded { value in
                            guard isSeekEnabled else {
                                isProgressDragging = false
                                onDragStateChanged(false)
                                return
                            }
                            onInteraction()
                            let progress = max(0, min(1, value.location.x / geometry.size.width))
                            onSeek(progress * duration)
                            onDragEnd()
                            isProgressDragging = false
                            onDragStateChanged(false)
                        }
                )
            }
            
            timeLabels(revealProgress: revealProgress)
        }
        .frame(maxHeight: .infinity)
        .padding(.horizontal, hPadding)
    }
    
    // MARK: - Spectrum Section
    
    private func visualizationSection(availableWidth: CGFloat, availableHeight: CGFloat, revealProgress: CGFloat) -> some View {
        let height = min(spectrumHeight, availableHeight)
        // Count first, then frame the slot at exactly what those segments need,
        // so nothing is clipped and no dead margin is left beside them.
        let count = visualizationSegmentCount(rowWidth: availableWidth)
        let expandedWidth = visualizationSlotWidth(count: count)
        return visualizationContent(
            count: count,
            width: expandedWidth,
            height: height
        )
        .isolatesFullscreenBottomControlRenderingFromGeometryAnimation()
        .frame(width: expandedWidth, height: height)
        .offset(x: expandedWidth * revealProgress)
        .opacity(1 - revealProgress)
        .frame(width: expandedWidth * (1 - revealProgress), height: height, alignment: .trailing)
        .clipped()
        .frame(maxHeight: .infinity, alignment: .center)
        .allowsHitTesting(!isRowHovered)
    }

    private func compactVisualizationProgress(size: CGSize, revealProgress: CGFloat) -> some View {
        let count = visualization == .spectrum
            ? compactSpectrumSegmentCount(for: size.width)
            : adaptiveSegmentCount(for: size.width)
        let filledWidth = progressWidth(in: size.width)
        let contentHeight = min(spectrumHeight, size.height)
        return ZStack {
            visualizationContent(count: count, width: size.width, height: contentHeight)
                .isolatesFullscreenBottomControlRenderingFromGeometryAnimation()
                .opacity(0.30)
                .mask {
                    compactVisualizationLabelMask(size: size, revealProgress: revealProgress)
                }

            visualizationContent(count: count, width: size.width, height: contentHeight)
                .isolatesFullscreenBottomControlRenderingFromGeometryAnimation()
                .mask(alignment: .leading) {
                    compactProgressMask(filledWidth: filledWidth, revealProgress: revealProgress)
                }
                .mask {
                    compactVisualizationLabelMask(size: size, revealProgress: revealProgress)
                }

            compactVisualizationTimeLabels(revealProgress: revealProgress)
                .zIndex(1)
        }
        .frame(width: size.width, height: size.height, alignment: .center)
        .clipped()
        .contentShape(Rectangle())
        .gesture(seekGesture(width: size.width))
    }

    @ViewBuilder
    private func compactVisualizationTimeLabels(revealProgress: CGFloat) -> some View {
        switch visualization {
        case .spectrum:
            compactSpectrumTimeLabels(revealProgress: revealProgress)
        case .led:
            timeLabels(revealProgress: revealProgress).offset(y: 2 * scale)
        case .off:
            EmptyView()
        }
    }

    private func compactSpectrumTimeLabels(revealProgress: CGFloat) -> some View {
        HStack(alignment: .bottom, spacing: 0) {
            elapsedLabel
            Spacer(minLength: 0)
            numericTimeLabel(time: duration)
        }
        .padding(.horizontal, hPadding)
        .padding(.bottom, compactSpectrumTimeBottomInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .opacity(revealProgress)
        .allowsHitTesting(false)
        .accessibilityHidden(!isRowHovered && !showsBuffering)
    }

    @ViewBuilder
    private func compactVisualizationLabelMask(size: CGSize, revealProgress: CGFloat) -> some View {
        ZStack {
            Rectangle()
                .fill(.white)

            if visualization == .spectrum {
                HStack(alignment: .bottom, spacing: 0) {
                    spectrumLabelCutout
                        .padding(.leading, hPadding)
                        .padding(.bottom, compactSpectrumTimeBottomInset)

                    Spacer(minLength: 0)

                    spectrumLabelCutout
                        .padding(.trailing, hPadding)
                        .padding(.bottom, compactSpectrumTimeBottomInset)
                }
                .frame(width: size.width, height: size.height, alignment: .bottom)
                .opacity(revealProgress)
            }
        }
        .compositingGroup()
        .frame(width: size.width, height: size.height)
    }

    private var spectrumLabelCutout: some View {
        RoundedRectangle(
            cornerRadius: compactSpectrumLabelCutoutHeight * 0.28,
            style: .continuous
        )
        .fill(.black)
        .frame(
            width: compactSpectrumLabelCutoutWidth,
            height: compactSpectrumLabelCutoutHeight
        )
        .blur(radius: compactSpectrumLabelCutoutFeather)
        .blendMode(.destinationOut)
    }

    @ViewBuilder
    private var elapsedLabel: some View {
        if showsBuffering {
            Text(NSLocalizedString("mini.buffering", comment: ""))
                .font(.system(size: timeFontSize, weight: .medium, design: .rounded))
                .foregroundStyle(timeColor)
                .lineLimit(1)
                .fixedSize()
        } else {
            numericTimeLabel(time: progress)
        }
    }

    private func numericTimeLabel(time: Double) -> some View {
        NumericTimeText(
            time: time,
            fontSize: timeFontSize,
            fontWeight: .medium,
            color: timeColor
        )
        .isolatesFullscreenBottomControlRenderingFromGeometryAnimation()
    }

    private func timeLabels(revealProgress: CGFloat) -> some View {
        HStack(spacing: timeSpacing) {
            elapsedLabel
            Spacer(minLength: 0)
            numericTimeLabel(time: duration)
        }
        .padding(.horizontal, hPadding)
        .offset(y: progressYOffset)
        .opacity(revealProgress)
        .allowsHitTesting(false)
        .accessibilityHidden(!isRowHovered && !showsBuffering)
    }

    @ViewBuilder
    private func visualizationContent(count: Int, width: CGFloat, height: CGFloat) -> some View {
        switch visualization {
        case .off:
            EmptyView()
        case .spectrum:
            MiniPlayerSpectrumView(
                isPlaying: isPlaying,
                isActive: isSpectrumActive,
                accentColor: spectrumFallbackColor,
                artworkColors: spectrumArtworkColors,
                usesDarkForeground: resolvedSpectrumUsesDarkForeground,
                scale: scale,
                isHovered: false,
                pausedBehavior: .minimalDots,
                capsuleCount: count,
                preferredWidth: width,
                preferredHeight: height,
                capsuleWidth: spectrumCapsuleWidth
            )
        case .led:
            LiveLedMeterView(
                dotSize: 10 * scale,
                spacing: 6 * scale,
                pillTint: nil,
                isPlaying: isPlaying,
                colorSchemeOverride: .dark,
                sdrColorSchemeOverride: ledToneVariant == .appleStyleBright
                    ? .dark
                    : (resolvedLEDUsesDarkForeground ? .light : .dark),
                levelToneVariant: ledToneVariant,
                ledCountOverride: count,
                showsStatusLight: true,
                overlaysStatusLightOnFirstLED: true,
                fillDirection: .leftToRight,
                drawsPill: false,
                horizontalPadding: 0,
                verticalPadding: 0
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func adaptiveSegmentCount(for width: CGFloat) -> Int {
        let elementWidth = visualization == .led ? 10 * scale : spectrumCapsuleWidth
        let spacing = visualization == .led ? 6 * scale : 4 * scale
        return max(3, Int((width + spacing) / (elementWidth + spacing)))
    }

    private func compactSpectrumSegmentCount(for width: CGFloat) -> Int {
        max(5, adaptiveSegmentCount(for: width))
    }


    /// Segment count for this row width. It follows the row, which is the room
    /// the visualizer actually shares with the progress track: the window width
    /// stays large while side panels or the fullscreen surface narrow the row.
    private func visualizationSegmentCount(rowWidth: CGFloat) -> Int {
        let baseline = visualizationBaselineCount
        guard adaptsWideVisualizationSegments else { return baseline }
        let extra = max(0, rowWidth - segmentGrowthStartWidth)
        var count = baseline + Int(extra / segmentGrowthStep)
        let ceiling = min(visualizationMaximumWidth, rowWidth - progressTrackReservedWidth)
        while count > baseline, visualizationSlotWidth(count: count) > ceiling {
            count -= 1
        }
        #if DEBUG
        if ProcessInfo.processInfo.environment["KMGCCC_SPECTRUM_DEBUG"] == "1" {
            Self.probeCount(count, slot: rowWidth)
        }
        #endif
        return count
    }

    #if DEBUG
    nonisolated(unsafe) private static var lastProbeCount = -1
    private static func probeCount(_ count: Int, slot: CGFloat) {
        guard count != lastProbeCount else { return }
        lastProbeCount = count
        NSLog("[SpectrumRow] slot=%.1f count=%d", slot, count)
    }
    #endif

    private func compactProgressMask(filledWidth: CGFloat, revealProgress: CGFloat) -> some View {
        let featherWidth = min(filledWidth, max(10, 18 * scale))
        let solidWidth = max(0, filledWidth - featherWidth)
        return HStack(spacing: 0) {
            Rectangle()
                .fill(.white)
                .frame(width: solidWidth)
            LinearGradient(
                colors: [.white, .white.opacity(Double(revealProgress))],
                startPoint: .leading,
                endPoint: .trailing
            )
            .frame(width: featherWidth)
        }
        .frame(width: filledWidth)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private func seekGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard isSeekEnabled else { return }
                onInteraction()
                if !isProgressDragging {
                    isProgressDragging = true
                    onDragStart()
                }
                onDragStateChanged(true)
                onSeek(max(0, min(1, value.location.x / width)) * duration)
            }
            .onEnded { value in
                guard isSeekEnabled else {
                    isProgressDragging = false
                    onDragStateChanged(false)
                    return
                }
                onSeek(max(0, min(1, value.location.x / width)) * duration)
                onDragEnd()
                isProgressDragging = false
                onDragStateChanged(false)
            }
    }
    
    // MARK: - Color Helpers

    /// Minimum lightness for progress/time colors (80% HSL)
    private static let minLightness: CGFloat = 0.80

    private func progressWidth(in totalWidth: CGFloat) -> CGFloat {
        guard duration > 0 else { return 0 }
        let p = progress / duration
        return totalWidth * CGFloat(max(0, min(1, p)))
    }

    private var progressFillColor: Color {
        let base = resolvedForegroundColor
        let resolved = resolvedEnforceBrightForeground
            ? enforceMinLightness(base, minLightness: Self.minLightness)
            : base
        return resolved.opacity(isSeekEnabled ? 0.9 : 0.5)
    }

    private var progressTrackColor: Color {
        let base = resolvedForegroundColor
        let resolved = resolvedEnforceBrightForeground
            ? enforceMinLightness(base, minLightness: Self.minLightness)
            : base
        return resolved.opacity(0.25)
    }

    private var timeColor: Color {
        let base = resolvedForegroundColor
        return resolvedEnforceBrightForeground
            ? enforceMinLightness(base, minLightness: Self.minLightness)
            : base
    }

    private var resolvedForegroundColor: Color {
        if let foregroundProfile {
            return foregroundProfile.primaryColor.opacity(0.96)
        }
        return foregroundColor ?? accentColor ?? Color.primary
    }

    private var spectrumFallbackColor: Color? {
        if let foregroundProfile {
            return foregroundProfile.primaryColor
        }
        return foregroundColor ?? accentColor
    }

    private var resolvedEnforceBrightForeground: Bool {
        foregroundProfile?.enforceBrightProgressForeground ?? enforceBrightForeground
    }

    private var resolvedSpectrumUsesDarkForeground: Bool {
        foregroundProfile?.spectrumUsesDarkForeground ?? spectrumUsesDarkForeground
    }

    private var resolvedLEDUsesDarkForeground: Bool {
        foregroundProfile?.isDarkForeground ?? resolvedSpectrumUsesDarkForeground
    }

    // MARK: - HSL Color Processing

    private func enforceMinLightness(_ color: Color, minLightness: CGFloat) -> Color {
        let nsColor = NSColor(color)
        guard let hsl = hslComponents(from: nsColor) else { return color }
        let targetL = max(hsl.l, minLightness)
        if targetL <= hsl.l + 0.000_001 { return color }
        let adjustedNSColor = rgbColorFromHsl(h: hsl.h, s: hsl.s, l: targetL)
        return ColorRenderingAdapter.makeSwiftUIColor(adjustedNSColor)
    }

    private func hslComponents(from color: NSColor) -> (h: CGFloat, s: CGFloat, l: CGFloat)? {
        guard let rgb = color.usingColorSpace(.deviceRGB) else { return nil }

        let r = clamp01(rgb.redComponent)
        let g = clamp01(rgb.greenComponent)
        let b = clamp01(rgb.blueComponent)

        let maxV = max(r, max(g, b))
        let minV = min(r, min(g, b))
        let delta = maxV - minV
        let l = (maxV + minV) * 0.5

        var h: CGFloat = 0
        if delta > 0.000_001 {
            if maxV == r {
                h = ((g - b) / delta).truncatingRemainder(dividingBy: 6)
            } else if maxV == g {
                h = ((b - r) / delta) + 2
            } else {
                h = ((r - g) / delta) + 4
            }
            h /= 6
            if h < 0 { h += 1 }
        }

        var s: CGFloat = 0
        if delta > 0.000_001 {
            s = delta / (1 - abs(2 * l - 1))
        }

        return (h: h, s: s, l: l)
    }

    private func rgbColorFromHsl(h: CGFloat, s: CGFloat, l: CGFloat) -> NSColor {
        let c = (1 - abs(2 * l - 1)) * s
        let hPrime = h * 6
        let x = c * (1 - abs(hPrime.truncatingRemainder(dividingBy: 2) - 1))

        var rp: CGFloat = 0
        var gp: CGFloat = 0
        var bp: CGFloat = 0

        switch hPrime {
        case 0..<1:
            rp = c; gp = x; bp = 0
        case 1..<2:
            rp = x; gp = c; bp = 0
        case 2..<3:
            rp = 0; gp = c; bp = x
        case 3..<4:
            rp = 0; gp = x; bp = c
        case 4..<5:
            rp = x; gp = 0; bp = c
        default:
            rp = c; gp = 0; bp = x
        }

        let m = l - c * 0.5
        return NSColor(
            calibratedRed: clamp01(rp + m),
            green: clamp01(gp + m),
            blue: clamp01(bp + m),
            alpha: 1.0
        )
    }

    private func clamp01(_ value: CGFloat) -> CGFloat {
        min(max(value, 0), 1)
    }
}

// MARK: - Preview

#Preview("Progress + Spectrum Row") { @MainActor in
    VStack(spacing: 40) {
        // With spectrum
        MiniPlayerProgressSpectrumRow(
            scale: 1.0,
            visualization: .spectrum,
            isPlaying: true,
            accentColor: .blue,
            progress: 45,
            duration: 180,
            onSeek: { _ in },
            onDragStart: {},
            onDragEnd: {}
        )
        .frame(height: 60)
        .background(Color.gray.opacity(0.1))
        
        // Without spectrum
        MiniPlayerProgressSpectrumRow(
            scale: 1.0,
            visualization: .off,
            isPlaying: true,
            accentColor: .blue,
            progress: 45,
            duration: 180,
            onSeek: { _ in },
            onDragStart: {},
            onDragEnd: {}
        )
        .frame(height: 60)
        .background(Color.gray.opacity(0.1))
    }
    .padding(40)
    .frame(width: 800)
}
