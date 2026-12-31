//
//  MenuBarStatusItemView.swift
//  myPlayer2
//
//  Custom NSView hosted inside NSStatusItem.button.
//  Renders the leading identifier (Muci bitmap wordmark or 6-band real-time spectrum),
//  the optional text area (song title marquee, single-line MelismaKit-aligned lyrics,
//  or transient track-change dynamic banner), and routes left / Option-left / right clicks.
//

import AppKit
import Foundation
import MelismaKit
import MotionKit
import MuciMenuBar
import MuciModels
import QuartzCore

/// Pure helper computing safe available width in the macOS menu bar for
/// text display or transient track-change banners.
nonisolated enum MenuBarWidthBudget {
    static let minimumUsefulTextWidth: CGFloat = 56
    static let minimumBannerWidth: CGFloat = 68

    static func effectiveMaxWidth(
        configuredMaxWidth: CGFloat,
        screenWidth: CGFloat?,
        hasNotch: Bool
    ) -> CGFloat {
        let clampedConfig = max(60, configuredMaxWidth)
        guard let screenWidth, screenWidth > 0 else {
            return clampedConfig
        }
        // Leave generous room for system clock, Control Center, and left app menus.
        let safeFraction: CGFloat = hasNotch ? 0.22 : 0.28
        let budget = max(0, floor(screenWidth * safeFraction) - 32)
        return min(clampedConfig, budget)
    }
}

@MainActor
final class MenuBarStatusItemView: NSView {

    // MARK: - Layout Constants

    private enum Metrics {
        static let iconOnlyHorizontalPadding: CGFloat = 5
        static let textModeHorizontalPadding: CGFloat = 6
        /// Extra room inside the capsule. A lone identifier needs less than a line of text.
        static let iconOnlyCapsulePadding: CGFloat = 2
        static let textModeCapsulePadding: CGFloat = 5
        /// Marks are drawn centered in this width, whatever room they take in the layout.
        static let iconCanvasWidth: CGFloat = 20
        static let iconTextSpacing: CGFloat = 5
        static let barHeight: CGFloat = 22
        static let bannerHoldDuration: TimeInterval = 3.6
        static let slotPlacementTimeout: TimeInterval = 0.4
    }

    // MARK: - Callbacks

    var onPreferredLengthChanged: ((CGFloat) -> Void)?
    var onLeftClick: (() -> Void)?
    var onOptionLeftClick: (() -> Void)?
    var onRightClick: (() -> Void)?

    // MARK: - Subviews

    private let capsuleBackdropView: NSView = {
        guard #available(macOS 27.0, *) else { return MenuBarCapsuleFillView() }
        let view = NSGlassEffectView()
        view.style = .clear
        view.tintColor = nil
        view.contentView = NSView()
        return view
    }()
    private let identifierShadeView = MenuBarIdentifierShadeView()
    /// Icon and text. Laid out from its left edge, and moved as a whole between the
    /// status item and `transitionOverlay`.
    private let foregroundView = NSView()
    private let iconContainer = NSView()
    private let nymphaeaView = MenuBarNymphaeaMarkView()
    private let wordmarkView = MenuBarBrandWordmarkView()
    private let spectrumView = MenuBarSpectrumIconView()

    private let textContainer = NSView()
    /// Softens the right edge of the title while the capsule is still opening.
    private let titleRevealMask = CAGradientLayer()
    private let lyricView = MenuBarSingleLineLyricView()
    private let titleView = MenuBarTitleView()

    // MARK: - State

    private var requestedIconStyle: AppSettings.MenuBarIconStyle = .wordmark
    /// Style on screen. Differs from the request only when there is no text to show and
    /// hiding the identifier would leave an empty item.
    private var iconStyle: AppSettings.MenuBarIconStyle = .wordmark
    private var previousIconStyle: AppSettings.MenuBarIconStyle = .wordmark
    private var wordmarkAudioReactiveEnabled = true
    private var spectrumAudioReactiveEnabled = true
    private var spectrumColorMode: AppSettings.MenuBarSpectrumColorMode = .monochrome
    private var wordmarkColorMode: AppSettings.MenuBarNymphaeaColorMode = .dualTone
    private var displayMode: AppSettings.MenuBarDisplayMode = .lyrics
    private var configuredMaxWidth: CGFloat = CGFloat(AppSettings.defaultMenuBarMaxTextWidth)
    private var fixedWidthEnabled = false
    private var capsuleBackgroundEnabled = false
    private var isPopoverPresented = false
    private var trackChangeBannerEnabled = true
    private var isAppWindowFocused = false

    private var currentTitle = ""
    private var hasTrack = false
    private var isPlaying = false
    private var playbackSource: PlaybackSource = .local
    private var externalCaptureEnabled = false
    private var externalRealAudioAvailable = false
    private var isVisibleInStatusBar = true

    // Track-change banner state (icon-only mode)
    private var bannerTitle: String?
    private var bannerHoldTimer: Timer?
    private var bannerExpansion = MotionRetargetState(
        value: 0,
        spec: MotionTokens.standard[.layout]
    )
    private var iconBlend = MotionRetargetState(
        value: 1, // 0 = previous style, 1 = current style
        spec: MotionTokens.standard[.control]
    )
    /// Slot length commands and the matching on-screen width of the capsule.
    private var slot = MenuBarSlotMotion(length: 30)
    private var hasInitializedLength = false
    private let transitionOverlay = MenuBarTransitionOverlay()
    private var isDrawnInOverlay = false
    private var overlayRightEdge: CGFloat = 0
    private var slotSettleTime: CFTimeInterval?
    private var activeSpaceObserver: NSObjectProtocol?
    private var animationLink: CADisplayLink?

    private var measuredTitleWidth: CGFloat = 0
    private var cachedCapsuleCornerRadius: CGFloat = -1
    private var cachedIconContainerSize: NSSize = .zero
    private var renderedDarkAppearance: Bool?

    private var motionPolicy: MotionPolicy {
        MotionPolicy.full.resolving(
            accessibilityReduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        )
    }

    // MARK: - Init

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        wantsLayer = true

        capsuleBackdropView.isHidden = true
        addSubview(capsuleBackdropView)
        identifierShadeView.isHidden = true
        addSubview(identifierShadeView)

        iconContainer.wantsLayer = true
        nymphaeaView.wantsLayer = true
        wordmarkView.wantsLayer = true
        spectrumView.wantsLayer = true
        iconContainer.addSubview(nymphaeaView)
        iconContainer.addSubview(wordmarkView)
        iconContainer.addSubview(spectrumView)
        foregroundView.wantsLayer = true
        foregroundView.addSubview(iconContainer)
        addSubview(foregroundView)

        textContainer.wantsLayer = true
        textContainer.layer?.masksToBounds = true
        textContainer.addSubview(titleView)
        textContainer.addSubview(lyricView)
        foregroundView.addSubview(textContainer)

        titleRevealMask.startPoint = CGPoint(x: 0, y: 0.5)
        titleRevealMask.endPoint = CGPoint(x: 1, y: 0.5)
        titleRevealMask.colors = [CGColor(gray: 1, alpha: 1), CGColor(gray: 1, alpha: 1), CGColor(gray: 1, alpha: 0)]

        lyricView.onPreferredWidthChanged = { [weak self] _ in
            self?.recomputeLayout()
        }
        lyricView.onHasActiveLyricChanged = { [weak self] _ in
            self?.syncContentVisibility()
            self?.recomputeLayout()
        }

        activeSpaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.returnContentToStatusItem()
            }
        }

        applyIconBlend(1)
        syncContentVisibility()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    isolated deinit {
        bannerHoldTimer?.invalidate()
        animationLink?.invalidate()
    }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        return visibleContentRect.contains(point) ? self : nil
    }

    /// The capsule's place in the status item, for hit testing and centering the popover
    /// arrow. The slot takes its final length at once, so this is never mid-animation.
    var visibleContentRect: NSRect {
        bounds
    }

    /// True for the helper window that draws the capsule while its width changes.
    func ownsWindow(_ window: NSWindow) -> Bool {
        transitionOverlay.owns(window)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let flags = event.modifierFlags.union(NSEvent.modifierFlags)
        if flags.contains(.control) {
            onRightClick?()
        } else if flags.contains(.option) {
            onOptionLeftClick?()
        } else {
            onLeftClick?()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        onRightClick?()
    }

    override func otherMouseDown(with event: NSEvent) {
        super.otherMouseDown(with: event)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // The system moves the live item to another window when the active display changes.
        returnContentToStatusItem()
        guard window != nil else { return }
        syncContentAppearance()
        updateTitleView()
        recomputeLayout()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        syncContentAppearance()
    }

    /// While AppKit snapshots the item it flips the appearance twice for every Space and
    /// display. Content is pinned to the plain light or dark look, so only a flip that
    /// really changes the tone makes the glass and text update.
    private func syncContentAppearance() {
        let isDark = isDarkMenuBarAppearance
        guard !isDrawnInOverlay, renderedDarkAppearance != isDark else { return }
        renderedDarkAppearance = isDark
        let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        capsuleBackdropView.appearance = appearance
        identifierShadeView.appearance = appearance
        foregroundView.appearance = appearance
        updateTitleView()
    }

    override func layout() {
        super.layout()
        layoutContent()
    }

    // MARK: - Public Updates

    func applySettings(
        iconStyle: AppSettings.MenuBarIconStyle,
        nymphaeaStyle: AppSettings.MenuBarNymphaeaStyle,
        nymphaeaColorMode: AppSettings.MenuBarNymphaeaColorMode,
        nymphaeaDotEffect: AppSettings.MenuBarNymphaeaDotEffect,
        wordmarkColorMode: AppSettings.MenuBarNymphaeaColorMode,
        wordmarkAudioReactiveEnabled: Bool,
        spectrumAudioReactiveEnabled: Bool,
        spectrumColorMode: AppSettings.MenuBarSpectrumColorMode,
        displayMode: AppSettings.MenuBarDisplayMode,
        maxTextWidth: Double,
        fixedWidthEnabled: Bool,
        capsuleBackgroundEnabled: Bool,
        trackChangeBannerEnabled: Bool,
        animated: Bool
    ) {
        let modeChanged = self.displayMode != displayMode
        let previousEffectiveMode = self.effectiveDisplayMode

        requestedIconStyle = iconStyle
        self.wordmarkAudioReactiveEnabled = wordmarkAudioReactiveEnabled
        self.spectrumAudioReactiveEnabled = spectrumAudioReactiveEnabled
        self.spectrumColorMode = spectrumColorMode
        self.wordmarkColorMode = wordmarkColorMode
        self.displayMode = displayMode
        self.configuredMaxWidth = CGFloat(maxTextWidth)
        self.fixedWidthEnabled = fixedWidthEnabled
        self.capsuleBackgroundEnabled = capsuleBackgroundEnabled
        self.trackChangeBannerEnabled = trackChangeBannerEnabled
        nymphaeaView.configure(style: nymphaeaStyle, colorMode: nymphaeaColorMode, dotEffect: nymphaeaDotEffect)
        wordmarkView.configure(colorMode: wordmarkColorMode)
        updateCapsuleVisibility()

        if displayMode != .iconOnly || !trackChangeBannerEnabled {
            cancelBanner(animated: false)
        }

        if modeChanged || previousEffectiveMode != effectiveDisplayMode {
            lyricView.setMaxDisplayWidth(effectiveMaxTextWidth())
        }

        updateSpectrumState()
        updateTitleView()
        syncContentVisibility()
        recomputeLayout(animated: animated)
    }

    func updatePlaybackState(
        hasTrack: Bool,
        title: String,
        isPlaying: Bool,
        source: PlaybackSource,
        externalCaptureEnabled: Bool,
        externalRealAudioAvailable: Bool,
        trackChanged: Bool
    ) {
        let titleChanged = self.currentTitle != title || self.hasTrack != hasTrack
        self.hasTrack = hasTrack
        self.currentTitle = title
        self.isPlaying = isPlaying
        self.playbackSource = source
        self.externalCaptureEnabled = externalCaptureEnabled
        self.externalRealAudioAvailable = externalRealAudioAvailable

        if titleChanged {
            measuredTitleWidth = ceil(MenuBarTitleView.measuredWidth(of: title)) + 4
        }

        if trackChanged {
            handleTrackChangeForBannerIfNeeded(hasTrack: hasTrack, title: title)
        }

        updateSpectrumState()
        updateTitleView()
        syncContentVisibility()
        recomputeLayout()
    }

    func updateLyricsCueSheet(
        _ cues: LyricsCueSheet?,
        currentTime: Double,
        isPlaying: Bool,
        resetState: Bool
    ) {
        lyricView.setMaxDisplayWidth(effectiveMaxTextWidth())
        lyricView.updateCueSheet(
            cues,
            currentTime: currentTime,
            isPlaying: isPlaying,
            resetState: resetState
        )
        syncContentVisibility()
        recomputeLayout()
    }

    func syncLyricsClock(time: Double, isPlaying: Bool, forceSeek: Bool) {
        lyricView.syncPlaybackClock(time: time, isPlaying: isPlaying, forceSeek: forceSeek)
    }

    func setAppWindowFocused(_ focused: Bool) {
        guard isAppWindowFocused != focused else { return }
        let previousEffective = effectiveDisplayMode
        isAppWindowFocused = focused
        guard previousEffective != effectiveDisplayMode else { return }
        if effectiveDisplayMode == .lyrics {
            lyricView.setMaxDisplayWidth(effectiveMaxTextWidth())
        }
        updateTitleView()
        syncContentVisibility()
        recomputeLayout()
    }

    func setPopoverPresented(_ presented: Bool) {
        guard isPopoverPresented != presented else { return }
        isPopoverPresented = presented
        if presented {
            // Freeze the slot so lyric changes never push the popover sideways.
            slot.snap(to: slot.committedLength)
            returnContentToStatusItem()
            updateCapsuleVisibility()
            layoutContent()
        } else {
            updateCapsuleVisibility()
            recomputeLayout()
        }
    }

    func updateSpectrumArtwork(_ artwork: MenuBarSpectrumArtwork?) {
        spectrumView.setArtwork(artwork)
    }

    var preferredLength: CGFloat {
        let textWidth = targetTextWidth()
        guard textWidth > 0.5 else { return iconOnlyLength }
        return max(
            iconOnlyLength,
            ceil(
                horizontalPadding(textPresence: 1) * 2
                    + Self.iconWidth(for: iconStyle)
                    + Self.iconTextSpacing(for: iconStyle)
                    + textWidth
            )
        )
    }

    private var iconOnlyLength: CGFloat {
        max(24, ceil(horizontalPadding(textPresence: 0) * 2 + Self.iconWidth(for: iconStyle)))
    }

    /// Room each identifier takes. The water lily is narrower than the other marks.
    private static func iconWidth(for style: AppSettings.MenuBarIconStyle) -> CGFloat {
        switch style {
        case .wordmark, .spectrum: return Metrics.iconCanvasWidth
        case .nymphaea: return 15
        case .hidden: return 0
        }
    }

    private static func iconTextSpacing(for style: AppSettings.MenuBarIconStyle) -> CGFloat {
        style == .hidden ? 0 : Metrics.iconTextSpacing
    }

    /// Interpolates a per-style measure while one identifier fades into another.
    private func blended(_ measure: (AppSettings.MenuBarIconStyle) -> CGFloat) -> CGFloat {
        let t = CGFloat(min(1, max(0, iconBlend.value)))
        return measure(previousIconStyle) * (1 - t) + measure(iconStyle) * t
    }

    private func updateCapsuleVisibility() {
        // Hide custom capsule while popover is open so macOS's native menu bar highlight shines cleanly.
        let hidden = !capsuleBackgroundEnabled || isPopoverPresented
        if capsuleBackdropView.isHidden != hidden {
            capsuleBackdropView.isHidden = hidden
        }
        // Only identifiers in color can come close to the capsule's own color.
        let shadeAlpha = blended { style in
            switch style {
            case .spectrum: spectrumColorMode == .artwork ? 1 : 0
            case .wordmark: wordmarkColorMode == .dualTone ? 1 : 0
            case .nymphaea, .hidden: 0
            }
        }
        let shadeHidden = hidden || shadeAlpha < 0.005
        if identifierShadeView.isHidden != shadeHidden {
            identifierShadeView.isHidden = shadeHidden
        }
        if abs(identifierShadeView.alphaValue - shadeAlpha) > 0.004 {
            identifierShadeView.alphaValue = shadeAlpha
        }
    }

    func teardown() {
        isVisibleInStatusBar = false
        returnContentToStatusItem()
        transitionOverlay.close()
        if let activeSpaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activeSpaceObserver)
            self.activeSpaceObserver = nil
        }
        cancelBanner(animated: false)
        stopAnimationLink()
        wordmarkView.audio.stop()
        nymphaeaView.conditions = .init()
        spectrumView.stop()
        lyricView.setActive(false)
    }

    // MARK: - Track-Change Dynamic Banner

    private func handleTrackChangeForBannerIfNeeded(hasTrack: Bool, title: String) {
        guard displayMode == .iconOnly,
              trackChangeBannerEnabled,
              hasTrack,
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            if !hasTrack {
                cancelBanner(animated: true)
            }
            return
        }

        let budget = effectiveMaxTextWidth()
        guard budget >= MenuBarWidthBudget.minimumBannerWidth else {
            // Menu bar space is too tight; skip banner cleanly.
            return
        }

        bannerTitle = title
        bannerHoldTimer?.invalidate()

        let now = CACurrentMediaTime()
        if motionPolicy != .disabled {
            bannerExpansion.retarget(to: 1, at: now)
            ensureAnimationLink()
        } else {
            bannerExpansion.snap(to: 1)
        }

        let timer = Timer(timeInterval: Metrics.bannerHoldDuration, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.collapseBanner()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        bannerHoldTimer = timer

        updateTitleView()
        syncContentVisibility()
        recomputeLayout()
    }

    private func collapseBanner() {
        bannerHoldTimer?.invalidate()
        bannerHoldTimer = nil
        if motionPolicy != .disabled {
            bannerExpansion.retarget(to: 0, at: CACurrentMediaTime())
            ensureAnimationLink()
        } else {
            bannerExpansion.snap(to: 0)
            bannerTitle = nil
            syncContentVisibility()
        }
        recomputeLayout()
    }

    private func cancelBanner(animated: Bool) {
        bannerHoldTimer?.invalidate()
        bannerHoldTimer = nil
        if animated && bannerExpansion.value > 0.01 && motionPolicy != .disabled {
            bannerExpansion.retarget(to: 0, at: CACurrentMediaTime())
            ensureAnimationLink()
        } else {
            bannerExpansion.snap(to: 0)
            bannerTitle = nil
        }
    }

    // MARK: - Animation Tick

    private func ensureAnimationLink() {
        guard animationLink == nil else { return }
        let link = self.displayLink(target: self, selector: #selector(handleAnimationTick(_:)))
        let fastest = Float(max(60, window?.screen?.maximumFramesPerSecond ?? 60))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: fastest, preferred: fastest)
        link.add(to: .main, forMode: .common)
        animationLink = link
    }

    private func stopAnimationLink() {
        animationLink?.invalidate()
        animationLink = nil
    }

    @objc private func handleAnimationTick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        var needsMoreFrames = false

        if iconBlend.isAnimating {
            if iconBlend.isSettled(at: now, positionEpsilon: 0.005, velocityEpsilon: 0.005) {
                iconBlend.snap(to: iconBlend.target)
                previousIconStyle = iconStyle
                updateSpectrumState()
            } else {
                iconBlend.advance(to: now)
                needsMoreFrames = true
            }
            applyIconBlend(iconBlend.value)
        }

        if bannerExpansion.isAnimating {
            if bannerExpansion.isSettled(at: now, positionEpsilon: 0.004, velocityEpsilon: 0.004) {
                bannerExpansion.snap(to: bannerExpansion.target)
                if bannerExpansion.target <= 0.001 {
                    bannerTitle = nil
                    syncContentVisibility()
                }
            } else {
                bannerExpansion.advance(to: now)
                needsMoreFrames = true
            }
        }

        if slot.isMoving {
            if let length = slot.advance(to: now) {
                onPreferredLengthChanged?(CGFloat(length))
            }
            layoutContent(syncLyricAtHostTime: now)
            if slot.isMoving {
                needsMoreFrames = true
                slotSettleTime = nil
            }
        } else {
            layoutContent()
        }

        if isDrawnInOverlay, !slot.isMoving {
            let settleTime = slotSettleTime ?? now
            slotSettleTime = settleTime
            if isSlotInPlace || now - settleTime > Metrics.slotPlacementTimeout {
                slotSettleTime = nil
                returnContentToStatusItem()
            } else {
                needsMoreFrames = true
            }
        }

        if !needsMoreFrames {
            stopAnimationLink()
        }
    }

    private func applyIconBlend(_ value: Double) {
        let t = CGFloat(min(1, max(0, value)))
        func alpha(for style: AppSettings.MenuBarIconStyle) -> CGFloat {
            if style == iconStyle && style == previousIconStyle { return 1 }
            if style == iconStyle { return t }
            if style == previousIconStyle { return 1 - t }
            return 0
        }

        let nAlpha = alpha(for: .nymphaea)
        let wAlpha = alpha(for: .wordmark)
        let sAlpha = alpha(for: .spectrum)

        nymphaeaView.alphaValue = nAlpha
        wordmarkView.alphaValue = wAlpha
        spectrumView.alphaValue = sAlpha

        nymphaeaView.isHidden = nAlpha <= 0.005
        wordmarkView.isHidden = wAlpha <= 0.005
        spectrumView.isHidden = sAlpha <= 0.005
    }

    // MARK: - Content Routing & Sizing

    private var effectiveDisplayMode: AppSettings.MenuBarDisplayMode {
        if displayMode == .lyrics && isAppWindowFocused {
            return .songTitle
        }
        return displayMode
    }

    private var showsLiveLyrics: Bool {
        effectiveDisplayMode == .lyrics && hasTrack && lyricView.hasActiveLyric
    }

    private var showsBanner: Bool {
        effectiveDisplayMode == .iconOnly && bannerTitle != nil
            && (bannerExpansion.value > 0.005 || bannerExpansion.target > 0.5)
    }

    private var showsSongTitle: Bool {
        guard hasTrack, !currentTitle.isEmpty else { return false }
        switch effectiveDisplayMode {
        case .songTitle:
            return true
        case .lyrics:
            // Automatically fall back to song title when no lyrics are available.
            return !lyricView.hasActiveLyric
        case .iconOnly:
            return showsBanner
        }
    }

    private func updateSpectrumState() {
        let transitioning = iconBlend.isAnimating && iconBlend.value < 0.99
        let spectrumVisible = isVisibleInStatusBar && (iconStyle == .spectrum || (transitioning && previousIconStyle == .spectrum))
        spectrumView.update(
            enabled: spectrumVisible,
            audioReactiveEnabled: spectrumAudioReactiveEnabled,
            colorMode: spectrumColorMode,
            isPlaying: isPlaying,
            source: playbackSource,
            externalCaptureEnabled: externalCaptureEnabled
        )

        func conditions(for style: AppSettings.MenuBarIconStyle, enabled: Bool) -> MenuBarAudioListener.Conditions {
            .init(
                isVisible: isVisibleInStatusBar
                    && (iconStyle == style || (transitioning && previousIconStyle == style)),
                isEnabled: enabled,
                isPlaying: isPlaying,
                isExternal: playbackSource.isExternal,
                externalCaptureEnabled: externalCaptureEnabled,
                hasLiveExternalAudio: externalRealAudioAvailable
            )
        }
        wordmarkView.audio.conditions = conditions(for: .wordmark, enabled: wordmarkAudioReactiveEnabled)
        nymphaeaView.conditions = conditions(for: .nymphaea, enabled: true)
    }

    private var isDarkMenuBarAppearance: Bool {
        let match = effectiveAppearance.bestMatch(from: [.darkAqua, .vibrantDark, .aqua, .vibrantLight])
        return match == .darkAqua || match == .vibrantDark
    }

    private func updateTitleView() {
        titleView.update(
            text: showsBanner ? (bannerTitle ?? currentTitle) : currentTitle,
            isScrollingAllowed: isPlaying || showsBanner,
            isDark: renderedDarkAppearance ?? isDarkMenuBarAppearance,
            isCentered: iconStyle == .hidden,
            policy: motionPolicy
        )
    }

    private func syncContentVisibility() {
        let lyricsActive = isVisibleInStatusBar && effectiveDisplayMode == .lyrics && hasTrack
        lyricView.setActive(lyricsActive)

        let showLyric = showsLiveLyrics
        let showTitle = !showLyric && showsSongTitle

        lyricView.isHidden = !showLyric
        titleView.isHidden = !showTitle
        textContainer.isHidden = !(showLyric || showTitle)
    }

    private func effectiveMaxTextWidth() -> CGFloat {
        let screen = window?.screen ?? NSScreen.main
        let hasNotch: Bool = {
            if #available(macOS 12.0, *), let screen {
                return screen.safeAreaInsets.top > 0
            }
            return false
        }()
        return MenuBarWidthBudget.effectiveMaxWidth(
            configuredMaxWidth: configuredMaxWidth,
            screenWidth: screen?.frame.width,
            hasNotch: hasNotch
        )
    }

    private func targetTextWidth() -> CGFloat {
        let maxW = effectiveMaxTextWidth()
        guard maxW >= MenuBarWidthBudget.minimumUsefulTextWidth else {
            return 0
        }

        if displayMode != .iconOnly && fixedWidthEnabled && hasTrack {
            lyricView.setMaxDisplayWidth(maxW)
            return maxW
        }

        if showsLiveLyrics {
            lyricView.setMaxDisplayWidth(maxW)
            return min(maxW, lyricView.preferredWidth)
        }

        if showsSongTitle {
            // A collapsing banner keeps its text while the capsule closes over it.
            let isCollapsing = effectiveDisplayMode == .iconOnly && bannerExpansion.target < 0.5
            return isCollapsing ? 0 : min(maxW, measuredTitleWidth)
        }

        return 0
    }

    private func horizontalPadding(textPresence: CGFloat) -> CGFloat {
        var iconOnly = Metrics.iconOnlyHorizontalPadding
        var text = Metrics.textModeHorizontalPadding
        if capsuleBackgroundEnabled {
            iconOnly += Metrics.iconOnlyCapsulePadding
            text += Metrics.textModeCapsulePadding
        }
        return iconOnly + (text - iconOnly) * textPresence
    }

    /// Horizontal positions inside a capsule of `width`. Everything derives from the width
    /// alone, so the icon and text move continuously while it animates.
    private func contentMetrics(width: CGFloat) -> (padding: CGFloat, textX: CGFloat, textWidth: CGFloat) {
        let presence = min(1, max(0, (width - iconOnlyLength) / 24))
        let padding = horizontalPadding(textPresence: presence)
        let textX = padding + blended(Self.iconWidth(for:)) + blended(Self.iconTextSpacing(for:)) * presence
        return (padding, textX, max(0, width - textX - padding))
    }

    /// Text can come and go with the song, so this runs before every layout pass.
    private func updateDisplayedIconStyle(animated: Bool) {
        let isEmpty = requestedIconStyle == .hidden && targetTextWidth() <= 0.5
        let style = isEmpty ? .wordmark : requestedIconStyle
        guard style != iconStyle else { return }
        previousIconStyle = iconStyle
        iconStyle = style
        if animated, motionPolicy != .disabled, window != nil {
            iconBlend.snap(to: 0)
            iconBlend.retarget(to: 1, at: CACurrentMediaTime())
            ensureAnimationLink()
        } else {
            previousIconStyle = style
            iconBlend.snap(to: 1)
        }
        applyIconBlend(iconBlend.value)
        updateSpectrumState()
        updateTitleView()
    }

    private func recomputeLayout(animated: Bool = true) {
        updateDisplayedIconStyle(animated: animated)
        // While the popover is open the slot stays put; closing it recomputes the length.
        guard !isPopoverPresented else {
            layoutContent()
            return
        }

        let length = Double(preferredLength)
        if hasInitializedLength, animated, motionPolicy != .disabled, window != nil {
            if abs(length - slot.targetLength) > 0.5 {
                if !slot.isMoving { moveContentToOverlayIfPossible() }
                if isDrawnInOverlay {
                    slot.retarget(to: length, at: CACurrentMediaTime())
                    ensureAnimationLink()
                } else {
                    // Hidden or auto-hiding menu bar: the system's own slide is the motion.
                    // Animating inside the item would re-snapshot it on every frame.
                    commitLength(length)
                }
            } else if !slot.isMoving {
                // Keep the empty strip lined up ahead of the next change.
                transitionOverlay.align(with: self)
            }
        } else {
            hasInitializedLength = true
            commitLength(length)
            returnContentToStatusItem()
        }
        layoutContent()
    }

    private func commitLength(_ length: Double) {
        let changed = length != slot.committedLength
        slot.snap(to: length)
        if changed { onPreferredLengthChanged?(CGFloat(length)) }
    }

    // MARK: - Transition Overlay

    private func moveContentToOverlayIfPossible() {
        guard !isDrawnInOverlay else { return }
        transitionOverlay.align(with: self)
        guard transitionOverlay.canCover(self),
              let rightEdge = transitionOverlay.rightEdge(of: self) else { return }
        isDrawnInOverlay = true
        slotSettleTime = nil
        overlayRightEdge = rightEdge
        moveContent(to: transitionOverlay.stage)
    }

    private func returnContentToStatusItem() {
        guard isDrawnInOverlay else { return }
        isDrawnInOverlay = false
        // Interrupted by a Space or display change: skip to the end of the motion.
        if slot.isMoving { commitLength(slot.targetLength) }
        syncContentAppearance()
        moveContent(to: self)
    }

    /// The system confirms each length change by moving the item's window to its final
    /// position. Until then the status item would draw in the wrong place.
    private var isSlotInPlace: Bool {
        guard let rightEdge = transitionOverlay.rightEdge(of: self) else { return true }
        return abs(rightEdge - overlayRightEdge) < 0.5
    }

    /// Both windows commit in one transaction, so the content is never missing or doubled.
    private func moveContent(to host: NSView) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        host.addSubview(capsuleBackdropView)
        host.addSubview(identifierShadeView)
        host.addSubview(foregroundView)
        layoutContent()
        CATransaction.commit()
    }

    // MARK: - Layout

    /// On-screen width of the capsule.
    private var visualWidth: CGFloat {
        guard hasInitializedLength else { return max(bounds.width, iconOnlyLength) }
        return CGFloat(isDrawnInOverlay ? slot.extent : slot.committedLength)
    }

    private func layoutContent(syncLyricAtHostTime hostTime: CFTimeInterval? = nil) {
        let height = bounds.height > 0 ? bounds.height : Metrics.barHeight
        let width = visualWidth
        let originX = isDrawnInOverlay ? overlayRightEdge - width : 0
        let metrics = contentMetrics(width: width)
        let settledLength = isPopoverPresented ? slot.committedLength : slot.targetLength
        let settledTextWidth = contentMetrics(width: CGFloat(settledLength)).textWidth

        let capsuleHeight = height >= 24 ? height - 2 : max(20, height)
        let capsuleY = floor((height - capsuleHeight) * 0.5)
        let capsuleInsetX: CGFloat = 1
        let capsuleFrame = NSRect(
            x: originX + capsuleInsetX,
            y: capsuleY,
            width: max(0, width - capsuleInsetX * 2),
            height: capsuleHeight
        )
        let cornerRadius = capsuleHeight * 0.5
        let iconFrame = NSRect(
            x: metrics.padding + (blended(Self.iconWidth(for:)) - Metrics.iconCanvasWidth) * 0.5,
            y: 0,
            width: Metrics.iconCanvasWidth,
            height: height
        )
        let textFrame = NSRect(x: metrics.textX, y: 0, width: metrics.textWidth, height: height)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if !rectsRoughlyEqual(capsuleBackdropView.frame, capsuleFrame) {
            capsuleBackdropView.frame = capsuleFrame
        }
        if !rectsRoughlyEqual(identifierShadeView.frame, capsuleFrame) {
            identifierShadeView.frame = capsuleFrame
        }
        if abs(cachedCapsuleCornerRadius - cornerRadius) > 0.05 {
            cachedCapsuleCornerRadius = cornerRadius
            (capsuleBackdropView as? NSGlassEffectView)?.cornerRadius = cornerRadius
        }
        updateCapsuleVisibility()

        let foregroundFrame = NSRect(x: originX, y: 0, width: width, height: height)
        if !rectsRoughlyEqual(foregroundView.frame, foregroundFrame) {
            foregroundView.frame = foregroundFrame
        }
        if !rectsRoughlyEqual(iconContainer.frame, iconFrame) {
            iconContainer.frame = iconFrame
        }
        if abs(cachedIconContainerSize.width - iconContainer.bounds.width) > 0.1
            || abs(cachedIconContainerSize.height - iconContainer.bounds.height) > 0.1 {
            cachedIconContainerSize = iconContainer.bounds.size
            nymphaeaView.frame = iconContainer.bounds
            wordmarkView.frame = iconContainer.bounds
            spectrumView.frame = iconContainer.bounds
            spectrumView.liveHeight = capsuleHeight - 5
        }
        if !rectsRoughlyEqual(textContainer.frame, textFrame) {
            textContainer.frame = textFrame
        }

        if !lyricView.isHidden {
            lyricView.settledViewportWidth = settledTextWidth
            lyricView.centering = iconStyle != .hidden ? .none : fixedWidthEnabled ? .maxWidth : .lineWidth
            if let hostTime {
                lyricView.isHostDrivingAnimation = true
                if !rectsRoughlyEqual(lyricView.frame, textContainer.bounds) {
                    lyricView.frame = textContainer.bounds
                }
                lyricView.syncFrameForHostAnimation(at: hostTime)
                lyricView.isHostDrivingAnimation = false
            } else if !rectsRoughlyEqual(lyricView.frame, textContainer.bounds) {
                lyricView.frame = textContainer.bounds
            }
        }

        // The title keeps its settled width, and the capsule simply uncovers it.
        if !titleView.isHidden {
            let titleWidth = max(settledTextWidth, min(effectiveMaxTextWidth(), measuredTitleWidth))
            let titleFrame = NSRect(x: 0, y: 0, width: titleWidth, height: height)
            if !rectsRoughlyEqual(titleView.frame, titleFrame) {
                titleView.frame = titleFrame
            }
            updateTitleRevealMask(visibleWidth: metrics.textWidth, titleWidth: titleWidth, height: height)
        } else if textContainer.layer?.mask != nil {
            textContainer.layer?.mask = nil
        }

        let textAlpha: CGFloat = effectiveDisplayMode == .iconOnly
            ? CGFloat(min(1, max(0, bannerExpansion.value)))
            : 1
        if abs(textContainer.alphaValue - textAlpha) > 0.005 {
            textContainer.alphaValue = textAlpha
        }

        CATransaction.commit()
    }

    private func updateTitleRevealMask(visibleWidth: CGFloat, titleWidth: CGFloat, height: CGFloat) {
        let covered = titleWidth - visibleWidth
        guard covered > 0.5, visibleWidth > 1 else {
            if textContainer.layer?.mask != nil { textContainer.layer?.mask = nil }
            return
        }
        let fade = min(16, covered, visibleWidth)
        titleRevealMask.frame = CGRect(x: 0, y: 0, width: visibleWidth, height: height)
        titleRevealMask.locations = [0, NSNumber(value: Double(1 - fade / visibleWidth)), 1]
        if textContainer.layer?.mask == nil { textContainer.layer?.mask = titleRevealMask }
    }

    private func rectsRoughlyEqual(_ lhs: NSRect, _ rhs: NSRect) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) < 0.1
            && abs(lhs.origin.y - rhs.origin.y) < 0.1
            && abs(lhs.size.width - rhs.size.width) < 0.1
            && abs(lhs.size.height - rhs.size.height) < 0.1
    }
}
