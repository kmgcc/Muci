//
//  MenuBarSingleLineLyricView.swift
//  myPlayer2
//
//  Lightweight GPU-composited single-line lyric renderer for the macOS menu bar.
//  Pre-rasterizes each active lyric line ONCE into Retina CGImage textures when
//  the line changes, then drives karaoke sweep, horizontal lookahead scrolling,
//  subtle long-syllable glow, and vertical line switches purely through CALayer
//  properties (zero per-frame CoreText/CoreGraphics redraws, zero offscreen
//  transparency layers, zero per-frame string scanning).
//

import AppKit
import CoreText
import Foundation
import MelismaKit
import MelismaModel
import MotionKit
import QuartzCore

@MainActor
public final class MenuBarSingleLineLyricView: NSView {

    // MARK: - Types

    private nonisolated struct MeasuredWord: @unchecked Sendable {
        let text: String
        let ctLine: CTLine
        let minX: Double
        let maxX: Double
        let width: Double
        let startTime: Double
        let endTime: Double
        let emphasis: MenuBarEmphasisEnvelope?
    }

    private nonisolated struct PreRenderedEmphasis: @unchecked Sendable {
        let envelope: MenuBarEmphasisEnvelope
        let image: CGImage
        let originX: CGFloat
        let width: CGFloat
        let height: CGFloat
        let originY: CGFloat
    }

    private nonisolated struct ToneTextures: @unchecked Sendable {
        let isDark: Bool
        let scale: CGFloat
        let unlitImage: CGImage?
        let litImage: CGImage?
        let preRenderedEmphases: [PreRenderedEmphasis]
    }

    private nonisolated struct RenderedLine: @unchecked Sendable {
        let lyric: MenuBarActiveLyric
        let words: [MeasuredWord]
        let trajectory: MenuBarSweepTrajectory
        let totalWidth: Double
        let ascent: CGFloat
        let descent: CGFloat
        let sweepCompleteTime: Double
        let emphasisCompleteTime: Double
        let isOverflowingReferenceWidth: Bool

        // Pre-rasterized textures (rebuilt only on line / appearance / backingScale change)
        var unlitImage: CGImage?
        var litImage: CGImage?
        var imageWidth: CGFloat
        var imageHeight: CGFloat
        var preRenderedEmphases: [PreRenderedEmphasis]
        /// Textures for the opposite menu bar tone, kept so a tone flip only swaps them.
        var alternateTextures: ToneTextures?
        var renderedAppearanceName: NSAppearance.Name?
        var renderedScale: CGFloat
    }

    private final class LineSlot {
        let containerLayer = CALayer()
        let unlitLayer = CALayer()
        let litMaskContainer = CALayer()
        let sweepMaskLayer = CAGradientLayer()
        let litLayer = CALayer()

        var emphasisBindings: [(envelope: MenuBarEmphasisEnvelope, layer: CALayer, baseX: CGFloat, baseY: CGFloat)] = []
        private var cachedMaskWidth: CGFloat = -1
        private var cachedMaskHeight: CGFloat = -1
        private var cachedWordTimed: Bool?

        static let noActions: [String: CAAction] = [
            "position": NSNull(),
            "bounds": NSNull(),
            "frame": NSNull(),
            "opacity": NSNull(),
            "contents": NSNull(),
            "contentsScale": NSNull(),
            "locations": NSNull(),
            "colors": NSNull(),
            "hidden": NSNull(),
            "mask": NSNull(),
        ]

        init() {
            containerLayer.actions = Self.noActions
            containerLayer.isHidden = true

            unlitLayer.actions = Self.noActions
            unlitLayer.anchorPoint = .zero

            litMaskContainer.actions = Self.noActions
            litMaskContainer.anchorPoint = .zero

            sweepMaskLayer.actions = Self.noActions
            sweepMaskLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            sweepMaskLayer.startPoint = CGPoint(x: 0, y: 0.5)
            sweepMaskLayer.endPoint = CGPoint(x: 1, y: 0.5)
            sweepMaskLayer.colors = [
                CGColor(gray: 1, alpha: 1),
                CGColor(gray: 1, alpha: 1),
                CGColor(gray: 1, alpha: 0),
                CGColor(gray: 1, alpha: 0),
            ]

            litLayer.actions = Self.noActions
            litLayer.anchorPoint = .zero

            litMaskContainer.addSublayer(litLayer)
            containerLayer.addSublayer(unlitLayer)
            containerLayer.addSublayer(litMaskContainer)
        }

        func clear() {
            containerLayer.isHidden = true
            unlitLayer.contents = nil
            litLayer.contents = nil
            for binding in emphasisBindings {
                binding.layer.removeFromSuperlayer()
            }
            emphasisBindings.removeAll(keepingCapacity: true)
            cachedWordTimed = nil
        }

        func bind(line: RenderedLine, viewportHeight: CGFloat) {
            containerLayer.isHidden = false

            let imageY = floor((viewportHeight - line.imageHeight) * 0.5)
            unlitLayer.contents = line.unlitImage
            unlitLayer.contentsScale = line.renderedScale
            unlitLayer.bounds = CGRect(x: 0, y: 0, width: line.imageWidth, height: line.imageHeight)
            unlitLayer.position = CGPoint(x: 0, y: imageY)

            for binding in emphasisBindings {
                binding.layer.removeFromSuperlayer()
            }
            emphasisBindings.removeAll(keepingCapacity: true)

            if line.lyric.isWordTimed {
                litMaskContainer.isHidden = false
                if cachedWordTimed != true {
                    litMaskContainer.mask = sweepMaskLayer
                    cachedWordTimed = true
                }
                litLayer.contents = line.litImage
                litLayer.contentsScale = line.renderedScale
                litLayer.bounds = CGRect(x: 0, y: 0, width: line.imageWidth, height: line.imageHeight)
                litLayer.position = CGPoint(x: 0, y: imageY)

                for item in line.preRenderedEmphases {
                    let layer = CALayer()
                    layer.actions = Self.noActions
                    layer.anchorPoint = .zero
                    layer.contents = item.image
                    layer.contentsScale = line.renderedScale
                    layer.bounds = CGRect(x: 0, y: 0, width: item.width, height: item.height)
                    layer.opacity = 0
                    layer.isHidden = true
                    // Place glow behind crisp lit glyphs inside the karaoke-masked container.
                    litMaskContainer.insertSublayer(layer, below: litLayer)
                    emphasisBindings.append((item.envelope, layer, item.originX, imageY + item.originY))
                }
            } else {
                litMaskContainer.isHidden = true
                if cachedWordTimed != false {
                    litMaskContainer.mask = nil
                    cachedWordTimed = false
                }
                litLayer.contents = nil
            }
        }

        func updateGeometryAndFrame(
            line: RenderedLine,
            viewportWidth: CGFloat,
            viewportHeight: CGFloat,
            maskSpanWidth: CGFloat,
            scrollX: CGFloat,
            sweepX: CGFloat,
            featherWidth: CGFloat,
            verticalOffset: CGFloat,
            opacity: Float,
            mediaTime: Double,
            reduceMotion: Bool
        ) {
            containerLayer.frame = CGRect(x: 0, y: verticalOffset, width: viewportWidth, height: viewportHeight)
            containerLayer.opacity = opacity

            let imageY = floor((viewportHeight - line.imageHeight) * 0.5)
            let originX = -scrollX
            unlitLayer.position = CGPoint(x: originX, y: imageY)

            guard line.lyric.isWordTimed else { return }

            litMaskContainer.frame = CGRect(x: 0, y: 0, width: viewportWidth, height: viewportHeight)
            litLayer.position = CGPoint(x: originX, y: imageY)

            // Size the sweep gradient mask to the stable max display span so capsule
            // width transitions never rebuild sweepMaskLayer.bounds/locations per frame.
            let targetSpanW = max(1, max(maskSpanWidth, viewportWidth))
            if abs(cachedMaskWidth - targetSpanW) > 0.5 || abs(cachedMaskHeight - viewportHeight) > 0.5 {
                cachedMaskWidth = targetSpanW
                cachedMaskHeight = viewportHeight
                let totalSpan = targetSpanW * 2 + featherWidth
                sweepMaskLayer.bounds = CGRect(x: 0, y: 0, width: totalSpan, height: max(1, viewportHeight))
                sweepMaskLayer.locations = [
                    0,
                    NSNumber(value: Double(targetSpanW / totalSpan)),
                    NSNumber(value: Double((targetSpanW + featherWidth) / totalSpan)),
                    1,
                ]
            }

            let halfFeather = featherWidth * 0.5
            let rawScreenSweepX = originX + sweepX
            let clampedSweepX = min(max(-halfFeather - 1, rawScreenSweepX), viewportWidth + halfFeather + 1)
            sweepMaskLayer.position = CGPoint(x: clampedSweepX, y: viewportHeight * 0.5)

            if !emphasisBindings.isEmpty {
                for binding in emphasisBindings {
                    if reduceMotion {
                        binding.layer.isHidden = true
                        continue
                    }
                    let sample = binding.envelope.sample(at: mediaTime, fontSize: 12.5)
                    let normalizedOpacity = Float(min(1, max(0, sample.glowOpacity / 0.55)))
                    if normalizedOpacity <= 0.015 {
                        if !binding.layer.isHidden {
                            binding.layer.isHidden = true
                        }
                    } else {
                        if binding.layer.isHidden {
                            binding.layer.isHidden = false
                        }
                        binding.layer.opacity = normalizedOpacity
                        binding.layer.position = CGPoint(x: originX + binding.baseX, y: binding.baseY)
                    }
                }
            }
        }
    }

    // MARK: - Appearance & Layout Constants

    private let fontSize: CGFloat = 12.5
    private let edgeFadeWidth: CGFloat = 16
    /// Width of the continuous feathered karaoke sweep across character/word boundaries.
    private let karaokeFeatherWidth: CGFloat = 18
    private let lineTimedEdgeHold: Double = 0.35
    private let glowCanvasPadding: CGFloat = 6

    // MARK: - Layer Hierarchy

    private let viewportLayer = CALayer()
    private let edgeFadeMaskLayer = CAGradientLayer()
    private let outgoingSlot = LineSlot()
    private let currentSlot = LineSlot()

    private var cachedEdgeFadeWidth: CGFloat = -1
    private var cachedEdgeFadeHeight: CGFloat = -1
    private var cachedLeadingFade: Double = -1
    private var cachedTrailingFade: Double = -1
    private var edgeFadeActive = false

    // MARK: - Playback & Cue State

    private var cues: LyricsCueSheet?
    private var cueIndex = MenuBarPreparedCueIndex(cues: nil)
    private var anchorMediaTime: Double = 0
    private var anchorHostTime: CFTimeInterval = CACurrentMediaTime()
    /// Monotonic floor during continuous playback so 4Hz transport ticks never
    /// nudge the feathered karaoke sweep backward.
    private var lastRenderedMediaTime: Double = 0
    private var isPlaying = false
    private var isActive = false
    private var maxDisplayWidth: CGFloat = 180

    public var onPreferredWidthChanged: ((CGFloat) -> Void)?
    public var onHasActiveLyricChanged: ((Bool) -> Void)?

    public private(set) var hasActiveLyric = false {
        didSet {
            if oldValue != hasActiveLyric {
                onHasActiveLyricChanged?(hasActiveLyric)
            }
        }
    }

    // MARK: - Active / Outgoing Line State

    private var currentLine: RenderedLine?
    private var outgoingLine: RenderedLine?
    private var outgoingScrollOffset: Double = 0
    private var outgoingSweepX: Double = 0
    private var lineTransition = MotionRetargetState(
        value: 1,
        spec: MotionTokens.standard[.control]
    )
    /// Smoothly damped horizontal scroll offset for the active line (in points).
    private var smoothScrollOffset: Double = 0
    private var lastTickHostTime: CFTimeInterval = 0
    private var lastSteppedHostTime: CFTimeInterval = 0
    private var lastReportedWidth: CGFloat = -1
    public var isHostDrivingAnimation = false
    /// Text width once the capsule stops moving. Scrolling is planned against it, so a
    /// line never starts panning just because the capsule is still opening.
    public var settledViewportWidth: CGFloat = 0

    /// Where a line that fits is placed. Each line is centered in its own settled width, so
    /// neither the incoming nor the outgoing line drifts while the capsule changes width.
    public enum Centering {
        case none
        /// The capsule fits each line.
        case lineWidth
        /// The capsule always has the maximum width.
        case maxWidth
    }
    public var centering: Centering = .none

    private func leadingInset(for line: RenderedLine) -> CGFloat {
        let width: CGFloat
        switch centering {
        case .none: return 0
        case .lineWidth: width = fittedWidth(of: line)
        case .maxWidth: width = maxDisplayWidth
        }
        return max(0, (width - CGFloat(line.totalWidth)) * 0.5)
    }

    // MARK: - Scheduling Timers

    private var displayLink: CADisplayLink?
    private var boundaryTimer: Timer?
    /// Next lyric line pre-rasterized off the main actor so Frame 0 of every
    /// line transition binds instantaneously with zero CPU stall.
    private var prewarmedLine: RenderedLine?
    private var prewarmTask: Task<Void, Never>?
    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    // MARK: - Init

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        viewportLayer.actions = LineSlot.noActions
        viewportLayer.masksToBounds = true
        viewportLayer.isGeometryFlipped = true
        layer?.addSublayer(viewportLayer)

        edgeFadeMaskLayer.actions = LineSlot.noActions
        edgeFadeMaskLayer.startPoint = CGPoint(x: 0, y: 0.5)
        edgeFadeMaskLayer.endPoint = CGPoint(x: 1, y: 0.5)

        viewportLayer.addSublayer(outgoingSlot.containerLayer)
        viewportLayer.addSublayer(currentSlot.containerLayer)
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    isolated deinit {
        displayLink?.invalidate()
        boundaryTimer?.invalidate()
        prewarmTask?.cancel()
    }

    public override var isFlipped: Bool { true }

    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshTexturesIfAppearanceOrScaleChanged()
        renderFrameNow()
        reconcileScheduling()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshTexturesIfAppearanceOrScaleChanged()
        renderFrameNow()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        refreshTexturesIfAppearanceOrScaleChanged()
        renderFrameNow()
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        viewportLayer.frame = bounds
        CATransaction.commit()
        // When displayLink or host capsule animation is already ticking, avoid
        // double-committing mid-frame during capsule width animations.
        if displayLink == nil && !isHostDrivingAnimation {
            renderFrameNow()
            reconcileScheduling()
        }
    }

    public override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        viewportLayer.frame = bounds
        CATransaction.commit()
        if displayLink == nil && !isHostDrivingAnimation {
            renderFrameNow()
            reconcileScheduling()
        }
    }

    // MARK: - Public API

    public func setActive(_ active: Bool) {
        guard isActive != active else { return }
        isActive = active
        if !active {
            stopDisplayLink()
            stopBoundaryTimer()
        } else {
            evaluateAtCurrentTime(allowHysteresis: false, animateTransition: false)
            renderFrameNow()
            reconcileScheduling()
        }
    }

    public func setMaxDisplayWidth(_ width: CGFloat) {
        let clamped = max(60, width)
        guard abs(maxDisplayWidth - clamped) > 0.5 else { return }
        maxDisplayWidth = clamped
        reportPreferredWidthIfNeeded()
        renderFrameNow()
        reconcileScheduling()
    }

    public func updateCueSheet(
        _ newCues: LyricsCueSheet?,
        currentTime: Double,
        isPlaying: Bool,
        resetState: Bool
    ) {
        let cuesChanged = cues != newCues
        if cuesChanged {
            cues = newCues
            cueIndex = MenuBarPreparedCueIndex(cues: newCues)
        }
        self.isPlaying = isPlaying
        let normalized = currentTime.isFinite ? max(0, currentTime) : 0
        anchorMediaTime = normalized
        anchorHostTime = CACurrentMediaTime()

        if resetState || cuesChanged {
            prewarmTask?.cancel()
            prewarmTask = nil
            prewarmedLine = nil
            lastRenderedMediaTime = normalized
            currentLine = nil
            outgoingLine = nil
            outgoingScrollOffset = 0
            outgoingSweepX = 0
            lineTransition.snap(to: 1)
            smoothScrollOffset = 0
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            currentSlot.clear()
            outgoingSlot.clear()
            CATransaction.commit()
        }

        evaluateAtCurrentTime(
            allowHysteresis: !(resetState || cuesChanged),
            animateTransition: !(resetState || cuesChanged) && isActive
        )
        renderFrameNow()
        reconcileScheduling()
    }

    public func syncPlaybackClock(time: Double, isPlaying: Bool, forceSeek: Bool) {
        let normalized = time.isFinite ? max(0, time) : 0
        let now = CACurrentMediaTime()
        let predicted = rawMediaTime(at: now)
        let delta = normalized - predicted

        let wasPlaying = self.isPlaying
        self.isPlaying = isPlaying

        if forceSeek || !isPlaying || !wasPlaying {
            anchorMediaTime = normalized
            anchorHostTime = now
            lastRenderedMediaTime = normalized
        } else if abs(delta) > 0.30 {
            anchorMediaTime = normalized
            anchorHostTime = now
            lastRenderedMediaTime = normalized
        } else if abs(delta) > 0.03 {
            let corrected = predicted + delta * 0.22
            anchorMediaTime = max(lastRenderedMediaTime, corrected)
            anchorHostTime = now
        }

        if forceSeek {
            evaluateAtCurrentTime(allowHysteresis: false, animateTransition: false)
            if let line = currentLine {
                smoothScrollOffset = desiredScrollOffset(
                    for: line,
                    at: normalized,
                    viewportWidth: effectiveViewportWidth()
                )
            }
            renderFrameNow()
        } else {
            let lineChanged = evaluateAtCurrentTime(allowHysteresis: true, animateTransition: true)
            // Only push an immediate GPU update here when displayLink is not already ticking
            // or when the active line just switched / play state changed.
            if displayLink == nil || lineChanged || wasPlaying != isPlaying {
                renderFrameNow()
            }
        }
        reconcileScheduling()
    }

    public var preferredWidth: CGFloat {
        guard let line = currentLine else { return 0 }
        return fittedWidth(of: line)
    }

    private func fittedWidth(of line: RenderedLine) -> CGFloat {
        min(maxDisplayWidth, ceil(CGFloat(line.totalWidth)) + 4)
    }

    // MARK: - Clock & Scheduling

    private func rawMediaTime(at hostTime: CFTimeInterval) -> Double {
        guard isPlaying else { return anchorMediaTime }
        return max(0, anchorMediaTime + (hostTime - anchorHostTime))
    }

    private func currentMediaTime(at hostTime: CFTimeInterval) -> Double {
        let raw = rawMediaTime(at: hostTime)
        if isPlaying {
            if raw >= lastRenderedMediaTime {
                lastRenderedMediaTime = raw
            }
            return lastRenderedMediaTime
        }
        lastRenderedMediaTime = raw
        return raw
    }

    private func effectiveViewportWidth() -> Double {
        if settledViewportWidth > 4 {
            return Double(settledViewportWidth)
        }
        let measured = Double(bounds.width)
        if measured > 4 {
            return measured
        }
        return Double(max(1, preferredWidth))
    }

    @discardableResult
    private func evaluateAtCurrentTime(allowHysteresis: Bool, animateTransition: Bool) -> Bool {
        let now = CACurrentMediaTime()
        let mediaTime = currentMediaTime(at: now)
        let resolved = MenuBarLyricScheduler.resolveLine(
            in: cueIndex,
            at: mediaTime,
            previousIndex: currentLine?.lyric.groupIndex,
            allowHysteresis: allowHysteresis
        )

        guard let resolved else {
            if currentLine != nil {
                currentLine = nil
                outgoingLine = nil
                outgoingScrollOffset = 0
                outgoingSweepX = 0
                lineTransition.snap(to: 1)
                smoothScrollOffset = 0
                hasActiveLyric = false
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                currentSlot.clear()
                outgoingSlot.clear()
                CATransaction.commit()
                reportPreferredWidthIfNeeded()
                return true
            } else {
                hasActiveLyric = false
            }
            return false
        }

        hasActiveLyric = true

        if currentLine?.lyric.groupIndex == resolved.groupIndex &&
            currentLine?.lyric.plainText == resolved.plainText {
            return false
        }

        let previous = currentLine
        let appearanceName = currentAppearanceName()
        let scale = currentBackingScale()
        let nextRendered: RenderedLine
        if var prewarmed = prewarmedLine,
           prewarmed.lyric.groupIndex == resolved.groupIndex,
           prewarmed.lyric.plainText == resolved.plainText {
            if prewarmed.renderedAppearanceName != appearanceName
                || abs(prewarmed.renderedScale - scale) > 0.01 {
                rasterizeTextures(into: &prewarmed, appearanceName: appearanceName, scale: scale)
            }
            nextRendered = prewarmed
            prewarmedLine = nil
        } else {
            nextRendered = buildRenderedLine(for: resolved)
        }
        currentLine = nextRendered

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if animateTransition, let previous, !reduceMotion {
            outgoingLine = previous
            outgoingScrollOffset = smoothScrollOffset
            outgoingSweepX = continuousSweepX(for: previous, at: mediaTime)
            outgoingSlot.bind(line: previous, viewportHeight: effectiveViewportHeight())
            let spec = dynamicLineTransitionSpec(from: previous, to: nextRendered)
            lineTransition = MotionRetargetState(value: 0, spec: spec)
            lineTransition.retarget(to: 1, at: now)
        } else {
            outgoingLine = nil
            outgoingScrollOffset = 0
            outgoingSweepX = 0
            outgoingSlot.clear()
            lineTransition.snap(to: 1)
        }
        currentSlot.bind(line: nextRendered, viewportHeight: effectiveViewportHeight())
        CATransaction.commit()

        smoothScrollOffset = desiredScrollOffset(
            for: nextRendered,
            at: mediaTime,
            viewportWidth: effectiveViewportWidth()
        )
        // Commit frame 0 of the vertical transition BEFORE notifying the host of
        // the new preferred width so any upfront status-item layout never flashes
        // the outgoing line at opacity 0 or the incoming line already at y = 0.
        applyFrameToLayers(at: mediaTime)
        reportPreferredWidthIfNeeded()
        schedulePrewarmNextLine(after: resolved.groupIndex)
        return true
    }

    private func schedulePrewarmNextLine(after currentGroupIndex: Int) {
        prewarmTask?.cancel()
        prewarmTask = nil

        guard let pos = cueIndex.positionByGroup[currentGroupIndex],
              pos + 1 < cueIndex.entries.count else {
            return
        }
        let nextEntry = cueIndex.entries[pos + 1]
        let nextLyric = MenuBarActiveLyric(
            groupIndex: nextEntry.groupIndex,
            line: nextEntry.line,
            plainText: nextEntry.plainText,
            isWordTimed: nextEntry.isWordTimed,
            startTime: nextEntry.startTime,
            endTime: nextEntry.endTime
        )
        let appearanceName = currentAppearanceName()
        let scale = currentBackingScale()
        let maxW = maxDisplayWidth
        let fontSz = fontSize
        let glowPad = glowCanvasPadding

        prewarmTask = Task { @MainActor [weak self] in
            let built = await Task.detached(priority: .utility) {
                return Self.buildRenderedLineOffMain(
                    for: nextLyric,
                    fontSize: fontSz,
                    glowCanvasPadding: glowPad,
                    maxDisplayWidth: maxW,
                    appearanceName: appearanceName,
                    scale: scale
                )
            }.value
            guard !Task.isCancelled, let self else { return }
            self.prewarmedLine = built
        }
    }

    private func effectiveViewportHeight() -> CGFloat {
        bounds.height > 1 ? bounds.height : 22
    }

    /// Computes a MelismaKit-aligned dynamic line-switch spring tuned to song tempo
    /// and inter-line breathing room: snappy for fast lyrics, unhurried for slow ballads.
    private func dynamicLineTransitionSpec(
        from previous: RenderedLine,
        to next: RenderedLine
    ) -> MotionSpec {
        let prevDuration = max(0.35, previous.lyric.endTime - previous.lyric.startTime)
        let nextDuration = max(0.35, next.lyric.endTime - next.lyric.startTime)
        let gap = max(0, next.lyric.startTime - previous.lyric.endTime)

        let phraseTempo = min(nextDuration, (prevDuration + nextDuration) * 0.5)
        let tempoFactor = min(1, max(0, (phraseTempo - 0.9) / 3.9))
        let gapFactor = min(1, max(0, gap / 1.4))
        let slowness = tempoFactor * 0.72 + gapFactor * 0.28

        let duration = 0.30 + slowness * 0.32
        let bounce = 0.03 + (1 - slowness) * 0.03
        return MotionTokens.standard.phaseSpec(
            for: .control,
            duration: duration,
            bounce: bounce
        )
    }

    private func reportPreferredWidthIfNeeded() {
        let width = preferredWidth
        if abs(width - lastReportedWidth) > 0.5 {
            lastReportedWidth = width
            onPreferredWidthChanged?(width)
        }
    }

    // MARK: - One-Time CoreText Measurement & Static Retina Texture Rasterization

    private func currentBackingScale() -> CGFloat {
        let raw = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        return max(1.0, min(3.0, raw))
    }

    private func currentAppearanceName() -> NSAppearance.Name {
        // Only the tone matters for the textures. AppKit alternates between vibrant and
        // plain variants while it snapshots the status item.
        let match = effectiveAppearance.bestMatch(from: [.darkAqua, .vibrantDark, .aqua, .vibrantLight]) ?? .darkAqua
        return Self.isDarkAppearance(match) ? .darkAqua : .aqua
    }

    private nonisolated static func isDarkAppearance(_ name: NSAppearance.Name) -> Bool {
        name == .darkAqua || name == .vibrantDark
    }

    private func applyCompositingFilter(for appearanceName: NSAppearance.Name) {
        let targetFilter = Self.isDarkAppearance(appearanceName) ? "plusL" : "plusD"
        if (layer?.compositingFilter as? String) != targetFilter {
            layer?.compositingFilter = targetFilter
        }
    }

    private func refreshTexturesIfAppearanceOrScaleChanged() {
        let appearanceName = currentAppearanceName()
        let scale = currentBackingScale()
        applyCompositingFilter(for: appearanceName)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if var line = currentLine,
           line.renderedAppearanceName != appearanceName || abs(line.renderedScale - scale) > 0.01 {
            rasterizeTextures(into: &line, appearanceName: appearanceName, scale: scale)
            currentLine = line
            currentSlot.bind(line: line, viewportHeight: effectiveViewportHeight())
        }
        if var line = outgoingLine,
           line.renderedAppearanceName != appearanceName || abs(line.renderedScale - scale) > 0.01 {
            rasterizeTextures(into: &line, appearanceName: appearanceName, scale: scale)
            outgoingLine = line
            outgoingSlot.bind(line: line, viewportHeight: effectiveViewportHeight())
        }
        CATransaction.commit()
    }

    private func buildRenderedLine(for lyric: MenuBarActiveLyric) -> RenderedLine {
        let appearanceName = currentAppearanceName()
        applyCompositingFilter(for: appearanceName)
        return Self.buildRenderedLineOffMain(
            for: lyric,
            fontSize: fontSize,
            glowCanvasPadding: glowCanvasPadding,
            maxDisplayWidth: maxDisplayWidth,
            appearanceName: appearanceName,
            scale: currentBackingScale()
        )
    }

    private nonisolated static func buildRenderedLineOffMain(
        for lyric: MenuBarActiveLyric,
        fontSize: CGFloat,
        glowCanvasPadding: CGFloat,
        maxDisplayWidth: CGFloat,
        appearanceName: NSAppearance.Name,
        scale: CGFloat
    ) -> RenderedLine {
        let font = NSFont.systemFont(ofSize: fontSize, weight: .medium)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ]

        var measuredWords: [MeasuredWord] = []
        var spans: [MenuBarWordSpan] = []
        var cursorX: Double = 0
        /// End of the last visible word. Trailing spaces take no room in the capsule.
        var inkEndX: Double = 0
        var maxAscent: CGFloat = font.ascender
        var maxDescent: CGFloat = abs(font.descender)
        var maxEmphasisEnd: Double = 0

        let sourceWords: [LyricWord] = lyric.line.words.isEmpty
            ? [LyricWord(text: lyric.plainText, range: lyric.line.range)]
            : lyric.line.words
        let lastInkIndex = sourceWords.lastIndex { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? -1

        measuredWords.reserveCapacity(sourceWords.count)
        spans.reserveCapacity(sourceWords.count)

        for (index, word) in sourceWords.enumerated() {
            let attr = NSAttributedString(string: word.text, attributes: attributes)
            let ctLine = CTLineCreateWithAttributedString(attr)
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            let typographicWidth = CTLineGetTypographicBounds(ctLine, &ascent, &descent, &leading)
            let wordWidth = max(0, Double(typographicWidth))
            maxAscent = max(maxAscent, ascent)
            maxDescent = max(maxDescent, descent)

            let isWhitespaceOnly = word.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let nextWordStart: Double? = sourceWords[(index + 1)...]
                .first {
                    !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        && $0.range.start.isFinite
                        && $0.range.start >= word.range.start
                }?
                .range.start

            let rawStart = word.range.start.isFinite ? word.range.start : lyric.startTime
            let rawEnd: Double
            if isWhitespaceOnly {
                rawEnd = rawStart
            } else if let explicitEnd = word.range.end, explicitEnd.isFinite, explicitEnd > rawStart {
                rawEnd = explicitEnd
            } else {
                rawEnd = max(rawStart, nextWordStart ?? lyric.endTime)
            }

            let emphasis = lyric.isWordTimed && !isWhitespaceOnly
                ? MenuBarEmphasisEnvelope.makeIfEligible(
                    wordText: word.text,
                    start: rawStart,
                    duration: rawEnd - rawStart,
                    isLast: index == lastInkIndex
                )
                : nil
            if let emphasis {
                maxEmphasisEnd = max(maxEmphasisEnd, emphasis.activeEndTime)
            }

            measuredWords.append(
                MeasuredWord(
                    text: word.text,
                    ctLine: ctLine,
                    minX: cursorX,
                    maxX: cursorX + wordWidth,
                    width: wordWidth,
                    startTime: rawStart,
                    endTime: rawEnd,
                    emphasis: emphasis
                )
            )
            if !isWhitespaceOnly && rawEnd > rawStart + 0.0005 {
                spans.append(
                    MenuBarWordSpan(
                        minX: cursorX,
                        maxX: cursorX + wordWidth,
                        startTime: rawStart,
                        endTime: rawEnd
                    )
                )
            }
            cursorX += wordWidth
            if !isWhitespaceOnly {
                inkEndX = cursorX - max(0, CTLineGetTrailingWhitespaceWidth(ctLine))
            }
        }

        let trajectory = MenuBarSweepTrajectory(spans: spans)
        let imageHeight = max(20, ceil(maxAscent + maxDescent + 4))
        let imageWidth = max(1, ceil(CGFloat(cursorX) + 2))

        var rendered = RenderedLine(
            lyric: lyric,
            words: measuredWords,
            trajectory: trajectory,
            totalWidth: inkEndX,
            ascent: maxAscent,
            descent: maxDescent,
            sweepCompleteTime: trajectory.finalEnd + 0.24,
            emphasisCompleteTime: maxEmphasisEnd,
            isOverflowingReferenceWidth: inkEndX > Double(maxDisplayWidth) + 1.5,
            unlitImage: nil,
            litImage: nil,
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            preRenderedEmphases: [],
            renderedAppearanceName: nil,
            renderedScale: scale
        )
        rasterizeTexturesOffMain(
            into: &rendered,
            glowCanvasPadding: glowCanvasPadding,
            appearanceName: appearanceName,
            scale: scale
        )
        return rendered
    }

    private func rasterizeTextures(
        into line: inout RenderedLine,
        appearanceName: NSAppearance.Name,
        scale: CGFloat
    ) {
        Self.rasterizeTexturesOffMain(
            into: &line,
            glowCanvasPadding: glowCanvasPadding,
            appearanceName: appearanceName,
            scale: scale
        )
    }

    private nonisolated static func rasterizeTexturesOffMain(
        into line: inout RenderedLine,
        glowCanvasPadding: CGFloat,
        appearanceName: NSAppearance.Name,
        scale: CGFloat
    ) {
        let isDark = isDarkAppearance(appearanceName)
        let previous = line.renderedAppearanceName.map { name in
            ToneTextures(
                isDark: isDarkAppearance(name),
                scale: line.renderedScale,
                unlitImage: line.unlitImage,
                litImage: line.litImage,
                preRenderedEmphases: line.preRenderedEmphases
            )
        }
        let cached = line.alternateTextures
        line.alternateTextures = previous?.isDark == isDark ? nil : previous
        if let cached, cached.isDark == isDark, abs(cached.scale - scale) <= 0.01 {
            line.unlitImage = cached.unlitImage
            line.litImage = cached.litImage
            line.preRenderedEmphases = cached.preRenderedEmphases
            line.renderedAppearanceName = appearanceName
            line.renderedScale = scale
            return
        }
        // White is added onto the capsule (plusLighter). Too much of it clips to pure white,
        // and the sung part no longer stands out from the rest.
        let activeColor = isDark
            ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.86)
            : CGColor(srgbRed: 0.06, green: 0.06, blue: 0.07, alpha: 0.92)
        let inactiveColor = isDark
            ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.30)
            : CGColor(srgbRed: 0.14, green: 0.14, blue: 0.16, alpha: 0.42)
        let baselineFromBottom = (line.imageHeight - line.ascent + line.descent) * 0.5

        if line.lyric.isWordTimed {
            line.unlitImage = makeLineImage(
                words: line.words,
                width: line.imageWidth,
                height: line.imageHeight,
                baselineFromBottom: baselineFromBottom,
                fillColor: inactiveColor,
                scale: scale
            )
            line.litImage = makeLineImage(
                words: line.words,
                width: line.imageWidth,
                height: line.imageHeight,
                baselineFromBottom: baselineFromBottom,
                fillColor: activeColor,
                scale: scale
            )

            var emphases: [PreRenderedEmphasis] = []
            // Soft white glow elevates sung emphasis on dark menu bars; omit halo on light
            // menu bars where light glow vanishes and dark halos turn muddy under plusDarker.
            if isDark {
                let glowColor = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.44)
                for word in line.words {
                    guard let envelope = word.emphasis, word.width > 0.5 else { continue }
                    let pad = glowCanvasPadding
                    let w = ceil(CGFloat(word.width) + pad * 2)
                    let h = ceil(line.imageHeight + pad * 2)
                    if let img = makeEmphasisWordImage(
                        ctLine: word.ctLine,
                        width: w,
                        height: h,
                        pad: pad,
                        baselineFromBottom: baselineFromBottom + pad,
                        fillColor: activeColor,
                        glowColor: glowColor,
                        glowRadius: CGFloat(max(1.2, envelope.peakGlowRadius)),
                        scale: scale
                    ) {
                        emphases.append(
                            PreRenderedEmphasis(
                                envelope: envelope,
                                image: img,
                                originX: CGFloat(word.minX) - pad,
                                width: w,
                                height: h,
                                originY: -pad
                            )
                        )
                    }
                }
            }
            line.preRenderedEmphases = emphases
        } else {
            line.unlitImage = makeLineImage(
                words: line.words,
                width: line.imageWidth,
                height: line.imageHeight,
                baselineFromBottom: baselineFromBottom,
                fillColor: activeColor,
                scale: scale
            )
            line.litImage = nil
            line.preRenderedEmphases = []
        }

        line.renderedAppearanceName = appearanceName
        line.renderedScale = scale
    }

    private nonisolated static func makeLineImage(
        words: [MeasuredWord],
        width: CGFloat,
        height: CGFloat,
        baselineFromBottom: CGFloat,
        fillColor: CGColor,
        scale: CGFloat
    ) -> CGImage? {
        let pixelW = max(1, Int(ceil(width * scale)))
        let pixelH = max(1, Int(ceil(height * scale)))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: pixelW,
                  height: pixelH,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else {
            return nil
        }

        ctx.scaleBy(x: scale, y: scale)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)
        ctx.setShouldSmoothFonts(true)
        ctx.setFillColor(fillColor)

        for word in words {
            ctx.textPosition = CGPoint(x: CGFloat(word.minX), y: baselineFromBottom)
            CTLineDraw(word.ctLine, ctx)
        }

        return ctx.makeImage()
    }

    private nonisolated static func makeEmphasisWordImage(
        ctLine: CTLine,
        width: CGFloat,
        height: CGFloat,
        pad: CGFloat,
        baselineFromBottom: CGFloat,
        fillColor: CGColor,
        glowColor: CGColor,
        glowRadius: CGFloat,
        scale: CGFloat
    ) -> CGImage? {
        let pixelW = max(1, Int(ceil(width * scale)))
        let pixelH = max(1, Int(ceil(height * scale)))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: pixelW,
                  height: pixelH,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else {
            return nil
        }

        ctx.scaleBy(x: scale, y: scale)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setShadow(offset: .zero, blur: glowRadius, color: glowColor)
        ctx.setFillColor(fillColor)
        ctx.textPosition = CGPoint(x: pad, y: baselineFromBottom)
        CTLineDraw(ctLine, ctx)
        return ctx.makeImage()
    }

    // MARK: - Whole-Line Continuous Feathered Sweep Position

    private func continuousSweepX(for line: RenderedLine, at mediaTime: Double) -> Double {
        let trajectory = line.trajectory
        guard line.lyric.isWordTimed, !trajectory.isEmpty else {
            return line.totalWidth + Double(karaokeFeatherWidth)
        }

        let halfFeather = Double(karaokeFeatherWidth) * 0.5
        let leadRamp = min(0.18, max(0.06, trajectory.firstDuration * 0.35))
        if mediaTime <= trajectory.firstStart - leadRamp {
            return trajectory.firstMinX - halfFeather
        }
        if mediaTime < trajectory.firstStart {
            let u = (mediaTime - (trajectory.firstStart - leadRamp)) / max(0.001, leadRamp)
            return (trajectory.firstMinX - halfFeather) + halfFeather * u
        }

        let tailRamp = 0.20
        if mediaTime >= trajectory.finalEnd + tailRamp {
            return line.totalWidth + halfFeather
        }
        if mediaTime > trajectory.finalEnd {
            let u = (mediaTime - trajectory.finalEnd) / tailRamp
            return trajectory.lastMaxX + (line.totalWidth - trajectory.lastMaxX + halfFeather) * u
        }

        return trajectory.sungX(at: mediaTime)
    }

    // MARK: - Continuous Scroll Tracking

    private func desiredScrollOffset(
        for line: RenderedLine,
        at mediaTime: Double,
        viewportWidth: Double
    ) -> Double {
        let maxScroll = line.totalWidth - viewportWidth
        guard viewportWidth > 1, maxScroll > 1.5 else {
            return 0
        }

        if line.lyric.isWordTimed {
            let plan = MenuBarSmartScrollPlanner.plan(
                trajectory: line.trajectory,
                totalWidth: line.totalWidth,
                viewportWidth: viewportWidth,
                currentTime: mediaTime,
                isWordTimed: true
            )
            return plan.targetOffset
        }

        let duration = max(0.4, line.lyric.endTime - line.lyric.startTime)
        let hold = min(lineTimedEdgeHold, duration * 0.18)
        let activeSpan = max(0.15, duration - hold * 2)
        let elapsed = mediaTime - (line.lyric.startTime + hold)
        let progress = min(1, max(0, elapsed / activeSpan))
        return maxScroll * progress
    }

    private func advanceScrollOffset(
        for line: RenderedLine,
        at mediaTime: Double,
        viewportWidth: Double,
        dt: Double
    ) {
        let maxScroll = max(0, line.totalWidth - viewportWidth)
        guard maxScroll > 1.5 else {
            smoothScrollOffset = 0
            return
        }

        let target = desiredScrollOffset(for: line, at: mediaTime, viewportWidth: viewportWidth)
        if reduceMotion || dt <= 0 || dt > 0.5 {
            smoothScrollOffset = target
        } else {
            let alpha = 1.0 - exp(-dt * 11.0)
            smoothScrollOffset += (target - smoothScrollOffset) * alpha
            if abs(target - smoothScrollOffset) < 0.15 {
                smoothScrollOffset = target
            }
        }

        if line.lyric.isWordTimed, !line.trajectory.isEmpty {
            let sungX = line.trajectory.sungX(at: mediaTime)
            let minSafeOffset = sungX - viewportWidth * 0.68
            let maxSafeOffset = sungX - viewportWidth * 0.14
            if smoothScrollOffset < minSafeOffset {
                smoothScrollOffset = min(maxScroll, minSafeOffset)
            } else if smoothScrollOffset > maxSafeOffset && sungX > viewportWidth * 0.14 {
                smoothScrollOffset = max(0, maxSafeOffset)
            }
        }

        smoothScrollOffset = min(max(0, smoothScrollOffset), maxScroll)
    }

    // MARK: - Scheduling (60fps GPU Updates Only When Visually Animating, 0% CPU When Static)

    private func reconcileScheduling() {
        let visible = isActive && window != nil && !isHiddenOrHasHiddenAncestor
        guard visible else {
            stopDisplayLink()
            stopBoundaryTimer()
            return
        }

        let now = CACurrentMediaTime()
        let mediaTime = currentMediaTime(at: now)

        if needsContinuousFrameTicks(at: mediaTime) {
            stopBoundaryTimer()
            startDisplayLinkIfNeeded()
        } else {
            stopDisplayLink()
            scheduleNextBoundaryTimerIfNeeded(at: mediaTime)
        }
    }

    private func needsContinuousFrameTicks(at mediaTime: Double) -> Bool {
        if outgoingLine != nil && lineTransition.isAnimating {
            return true
        }
        guard isPlaying, let line = currentLine else {
            return false
        }

        let viewportWidth = effectiveViewportWidth()
        let overflows = line.totalWidth - viewportWidth > 1.5

        if line.lyric.isWordTimed {
            if mediaTime <= line.sweepCompleteTime || mediaTime <= line.emphasisCompleteTime {
                return true
            }
            if overflows {
                let target = desiredScrollOffset(for: line, at: mediaTime, viewportWidth: viewportWidth)
                if abs(target - smoothScrollOffset) > 0.25 {
                    return true
                }
            }
            return false
        }

        // Line-timed lyric only needs continuous frame ticks while overflowing and panning.
        return overflows && mediaTime <= line.lyric.endTime
    }

    private func startDisplayLinkIfNeeded() {
        guard displayLink == nil else { return }
        let link = self.displayLink(target: self, selector: #selector(handleDisplayTick(_:)))
        // Never below 60 fps, so line changes and karaoke sweeps stay continuous.
        let fastest = Float(max(60, window?.screen?.maximumFramesPerSecond ?? 60))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: fastest, preferred: fastest)
        link.add(to: .main, forMode: .common)
        lastTickHostTime = CACurrentMediaTime()
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        lastTickHostTime = 0
    }

    private func scheduleNextBoundaryTimerIfNeeded(at mediaTime: Double) {
        stopBoundaryTimer()
        guard isActive, isPlaying, !cueIndex.isEmpty else { return }
        guard let nextTime = MenuBarLyricScheduler.nextBoundaryTime(
            in: cueIndex,
            after: mediaTime,
            currentGroupIndex: currentLine?.lyric.groupIndex
        ) else {
            return
        }

        let delay = max(0.03, min(10.0, nextTime - mediaTime))
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleBoundaryTimerFired()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        boundaryTimer = timer
    }

    private func stopBoundaryTimer() {
        boundaryTimer?.invalidate()
        boundaryTimer = nil
    }

    private func handleBoundaryTimerFired() {
        stopBoundaryTimer()
        guard isActive, window != nil else { return }
        evaluateAtCurrentTime(allowHysteresis: true, animateTransition: true)
        renderFrameNow()
        reconcileScheduling()
    }

    /// Synchronized frame entry point invoked by the host status-item view during
    /// capsule width animations so glass backdrop, icon, viewport, and vertical
    /// lyric slide all commit in a single atomic CATransaction on the same vsync.
    public func syncFrameForHostAnimation(at now: CFTimeInterval) {
        guard isActive, window != nil, !isHidden else { return }
        stepAnimationAndRender(at: now)
    }

    @objc private func handleDisplayTick(_ link: CADisplayLink) {
        guard isActive, window != nil else {
            stopDisplayLink()
            return
        }

        let now = CACurrentMediaTime()
        if now - lastSteppedHostTime < 0.004 {
            return
        }
        stepAnimationAndRender(at: now)
    }

    private func stepAnimationAndRender(at now: CFTimeInterval) {
        lastSteppedHostTime = now
        let dt = lastTickHostTime > 0 ? min(0.05, max(0, now - lastTickHostTime)) : (1.0 / 60.0)
        lastTickHostTime = now

        let mediaTime = currentMediaTime(at: now)
        evaluateAtCurrentTime(allowHysteresis: true, animateTransition: true)

        if outgoingLine != nil {
            if lineTransition.isSettled(at: now, positionEpsilon: 0.004, velocityEpsilon: 0.004) {
                lineTransition.snap(to: 1)
                outgoingLine = nil
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                outgoingSlot.clear()
                CATransaction.commit()
            } else {
                lineTransition.advance(to: now)
            }
        }

        if let line = currentLine {
            advanceScrollOffset(
                for: line,
                at: mediaTime,
                viewportWidth: effectiveViewportWidth(),
                dt: dt
            )
        }

        applyFrameToLayers(at: mediaTime)

        if !needsContinuousFrameTicks(at: mediaTime) {
            stopDisplayLink()
            scheduleNextBoundaryTimerIfNeeded(at: mediaTime)
        }
    }

    private func renderFrameNow() {
        let now = CACurrentMediaTime()
        let mediaTime = currentMediaTime(at: now)
        applyFrameToLayers(at: mediaTime)
    }

    // MARK: - Pure GPU CALayer Frame Update

    private func applyFrameToLayers(at mediaTime: Double) {
        let width = bounds.width
        let height = bounds.height
        guard width > 1, height > 1 else { return }

        let progress = CGFloat(min(1, max(0, lineTransition.value)))
        let isReducedMotion = reduceMotion
        var leadingFade: Double = 0
        var trailingFade: Double = 0

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if let outgoing = outgoingLine, progress < 0.999 {
            let maxScroll = max(0, outgoing.totalWidth - Double(width))
            let clampedScroll = maxScroll > 1.5 ? min(max(0, outgoingScrollOffset), maxScroll) : 0
            // Fade the outgoing line early and decisively while preserving visible
            // upward motion across the opening frames of the transition.
            let outLinear = max(0, 1 - progress * 1.45)
            let outOpacity = Float(outLinear * outLinear)
            // A shrinking capsule closes over the outgoing line with a soft edge.
            let outgoingOverflow = min(1, max(0, (maxScroll - clampedScroll) / 12.0))
            trailingFade = outgoingOverflow * min(1, Double(outOpacity) * 4)
            outgoingSlot.updateGeometryAndFrame(
                line: outgoing,
                viewportWidth: width,
                viewportHeight: height,
                maskSpanWidth: maxDisplayWidth,
                scrollX: CGFloat(clampedScroll) - leadingInset(for: outgoing),
                sweepX: CGFloat(outgoingSweepX),
                featherWidth: karaokeFeatherWidth,
                // viewportLayer uses double-flipped (bottom-up) child coordinates so
                // +Y moves upward out of the bar and -Y enters from below.
                verticalOffset: progress * 11.0,
                opacity: outOpacity,
                mediaTime: mediaTime,
                reduceMotion: isReducedMotion
            )
        }

        if let current = currentLine {
            let maxScroll = max(0, current.totalWidth - Double(width))
            let isOverflowing = maxScroll > 1.5
            let clampedScroll = isOverflowing ? min(max(0, smoothScrollOffset), maxScroll) : 0
            let sweepX = continuousSweepX(for: current, at: mediaTime)

            if isOverflowing {
                var lead = min(1, max(0, clampedScroll / 12.0))
                if current.lyric.isWordTimed, !current.trajectory.isEmpty {
                    let sungScreenX = sweepX - clampedScroll
                    let safeFactor = sungScreenX > 18 ? 1.0 : max(0, (sungScreenX - 6) / 12.0)
                    lead *= safeFactor
                }
                leadingFade = lead
                trailingFade = max(trailingFade, min(1, max(0, (maxScroll - clampedScroll) / 12.0)))
            }

            let inOffsetY = outgoingLine != nil ? -(1 - progress) * 11.0 : 0
            let inOpacity = outgoingLine != nil ? Float(min(1, progress * 1.35)) : 1.0
            currentSlot.updateGeometryAndFrame(
                line: current,
                viewportWidth: width,
                viewportHeight: height,
                maskSpanWidth: maxDisplayWidth,
                scrollX: CGFloat(clampedScroll) - leadingInset(for: current),
                sweepX: CGFloat(sweepX),
                featherWidth: karaokeFeatherWidth,
                verticalOffset: inOffsetY,
                opacity: inOpacity,
                mediaTime: mediaTime,
                reduceMotion: isReducedMotion
            )
        }

        updateEdgeFadeMask(
            width: width,
            height: height,
            leadingStrength: leadingFade,
            trailingStrength: trailingFade
        )

        CATransaction.commit()
    }

    private func updateEdgeFadeMask(
        width: CGFloat,
        height: CGFloat,
        leadingStrength: Double,
        trailingStrength: Double
    ) {
        let needsFade = leadingStrength > 0.01 || trailingStrength > 0.01
        if !needsFade {
            if edgeFadeActive {
                viewportLayer.mask = nil
                edgeFadeActive = false
            }
            return
        }

        if !edgeFadeActive {
            viewportLayer.mask = edgeFadeMaskLayer
            edgeFadeActive = true
        }

        let sizeChanged = abs(cachedEdgeFadeWidth - width) > 0.5 || abs(cachedEdgeFadeHeight - height) > 0.5
        if sizeChanged {
            cachedEdgeFadeWidth = width
            cachedEdgeFadeHeight = height
            let fade = min(edgeFadeWidth, width * 0.22)
            edgeFadeMaskLayer.frame = CGRect(x: 0, y: 0, width: width, height: height)
            edgeFadeMaskLayer.locations = [
                0,
                NSNumber(value: Double(min(0.45, fade / max(1, width)))),
                NSNumber(value: Double(max(0.55, 1 - fade / max(1, width)))),
                1,
            ]
        }

        if sizeChanged
            || abs(cachedLeadingFade - leadingStrength) > 0.01
            || abs(cachedTrailingFade - trailingStrength) > 0.01 {
            cachedLeadingFade = leadingStrength
            cachedTrailingFade = trailingStrength
            let opaque = CGColor(gray: 1, alpha: 1)
            let lead = CGColor(gray: 1, alpha: CGFloat(1 - leadingStrength))
            let trail = CGColor(gray: 1, alpha: CGFloat(1 - trailingStrength))
            edgeFadeMaskLayer.colors = [lead, opaque, opaque, trail]
        }
    }
}
