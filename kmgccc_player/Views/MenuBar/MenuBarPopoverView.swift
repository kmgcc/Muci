//
//  MenuBarPopoverView.swift
//  myPlayer2
//
//  Compact, restrained native macOS menu bar playback panel.
//  Shares PlaybackCoordinator, PlayerViewModel, the library session, ThemeStore,
//  MotionKit, MelismaKit lyrics & controls, NumericTimeText, and PlaybackModeSlider.
//

import AppKit
import MelismaControls
import MelismaKit
import MotionKit
import PopupKit
import SwiftUI

/// Observable lifecycle bridge driven by MenuBarController when the NSPopover
/// opens and closes so panel-only rendering stops immediately on close.
@MainActor
@Observable
final class MenuBarPopoverLifecycleState {
    var isPresented = false
    var presentationGeneration = 0
    /// Live dark/light polarity mirroring `NSStatusItem.button.effectiveAppearance`
    /// so the popover stays unified with the macOS menu bar regardless of Muci's
    /// in-app manual Light/Dark setting.
    var menuBarColorScheme: ColorScheme = .dark
    /// Set when the popover opens over a focused Muci window that already shows lyrics.
    var hidesLyrics = false

    func markPresented() {
        presentationGeneration += 1
        isPresented = true
    }

    func markDismissed() {
        isPresented = false
    }
}

struct MenuBarPopoverView: View {
    private static let externalArtworkCacheTrackID = UUID(
        uuidString: "00000000-0000-0000-0000-0000000000A2"
    )!

    private enum ExpandedRightControl: Equatable {
        case none
        case playOrder
        case playbackSource
    }

    let lifecycle: MenuBarPopoverLifecycleState
    let onOpenMainWindow: () -> Void
    let onDismissPopover: () -> Void

    @Environment(PlaybackCoordinator.self) private var playbackCoordinator
    @Environment(PlayerViewModel.self) private var playerVM
    @Environment(\.libraryTrackActions) private var trackActions
    @Environment(LibraryCacheServices.self) private var cacheServices
    @Environment(AppSettings.self) private var settings
    @EnvironmentObject private var themeStore: ThemeStore

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.motionTokens) private var motionTokens
    @Environment(\.motionPolicy) private var configuredMotionPolicy

    @State private var artworkImage: NSImage?
    @State private var isShowingQueue = false
    @State private var isDraggingProgress = false
    @State private var dragProgressTime: Double = 0
    @State private var expandedRightControl: ExpandedRightControl = .none
    @State private var isHoveringRightControls = false
    @State private var isDraggingRightControl = false
    @State private var hoverCollapseTask: Task<Void, Never>?
    @State private var transportFadeTask: Task<Void, Never>?
    @State private var isNextButtonHidden = false
    @State private var isPlayButtonHidden = false
    @State private var isPreviousButtonHidden = false
    @State private var likeBounceTrigger = 0

    private let panelWidth: CGFloat = 286
    private let middleStageHeight: CGFloat = 224
    private let collapsedPillWidth: CGFloat = 34
    private let expandedLocalModeWidth: CGFloat = 152
    private let expandedExternalModeWidth: CGFloat = 132
    private let queueButtonWidth: CGFloat = 28
    private let controlPillHeight: CGFloat = 28
    /// An expanded capsule stays open this far around the controls, and this long once the
    /// pointer has left, so a slightly crooked move still reaches its button.
    private let hoverMargin: CGFloat = 12
    private let hoverGrace: Duration = .milliseconds(500)

    private var motionPolicy: MotionPolicy {
        configuredMotionPolicy.resolving(accessibilityReduceMotion: reduceMotion)
    }

    private var controlAnimation: Animation? {
        motionPolicy.animation(for: motionTokens[.control])
    }

    /// Crisp, composed spring for capsule expansion without wild edge overshoot.
    private var elasticCapsuleSpec: MotionSpec {
        motionTokens.phaseSpec(
            for: .control,
            duration: 0.36,
            bounce: 0.08,
            blendDuration: 0.05
        )
    }

    private var effectivePopoverScheme: ColorScheme {
        lifecycle.menuBarColorScheme
    }

    private var popoverSemantic: SemanticPalette {
        themeStore.semanticPalette(for: effectivePopoverScheme)
    }

    private var plusBlendTextColors: PlusBlendTextColorSet {
        let polarity: ArtworkForegroundPolarity = effectivePopoverScheme == .dark
            ? .lightOnDarkBackground
            : .darkOnLightBackground
        return popoverSemantic.plusBlendText.profile(for: polarity).colors
    }

    private var resolvedAccentNSColor: NSColor {
        themeStore.accentNSColor(for: effectivePopoverScheme)
    }

    private var accentColor: Color {
        themeStore.usesFallbackThemeColor
            ? Color.accentColor
            : ColorRenderingAdapter.makeSwiftUIColor(resolvedAccentNSColor)
    }

    private var controlPrimaryColor: Color {
        let tuned = AccentColorPolicy.productionMiniPlayerControlColor(
            base: resolvedAccentNSColor,
            scheme: effectivePopoverScheme
        )
        return ColorRenderingAdapter.makeSwiftUIColor(tuned).opacity(effectivePopoverScheme == .dark ? 0.96 : 0.92)
    }

    /// Complementary accent from Muci's OKLCH color system, reserved for distinct
    /// secondary active states (liked heart & active queue role).
    private var complementaryControlColor: Color {
        let tuned = AccentColorPolicy.productionMiniPlayerControlColor(
            base: popoverSemantic.complementaryAccent,
            scheme: effectivePopoverScheme
        )
        return ColorRenderingAdapter.makeSwiftUIColor(tuned).opacity(effectivePopoverScheme == .dark ? 0.96 : 0.92)
    }

    /// Calm, subtly theme-tinted primary text for song title.
    private var tintedPrimaryTextColor: Color {
        ColorRenderingAdapter.makeSwiftUIColor(popoverSemantic.appForeground.primary)
    }

    /// Soft neutral foreground for unlit secondary buttons (unliked heart, open window, closed queue).
    private var neutralIconColor: Color {
        ColorRenderingAdapter.makeSwiftUIColor(popoverSemantic.appForeground.secondary)
            .opacity(effectivePopoverScheme == .dark ? 0.84 : 0.78)
    }

    private var controlDisabledColor: Color {
        ColorRenderingAdapter.makeSwiftUIColor(popoverSemantic.appForeground.disabled)
    }

    private var isAnyRightControlExpanded: Bool {
        expandedRightControl != .none
    }

    private var showsLyrics: Bool {
        !isShowingQueue && !lifecycle.hidesLyrics
    }

    var body: some View {
        let presentation = playbackCoordinator.stablePresentation

        VStack(spacing: 11) {
            controlsRow(presentation: presentation)

            MenuBarProgressRow(
                isDragging: $isDraggingProgress,
                dragTime: $dragProgressTime,
                fillColor: controlPrimaryColor.opacity(0.92),
                trackColor: ColorRenderingAdapter.makeSwiftUIColor(popoverSemantic.appForeground.quaternary)
                    .opacity(effectivePopoverScheme == .dark ? 0.55 : 0.45),
                timeColor: ColorRenderingAdapter.makeSwiftUIColor(plusBlendTextColors.tertiary),
                timeBlendMode: effectivePopoverScheme == .dark ? .plusLighter : .plusDarker
            )
            .padding(.horizontal, 5)

            if showsLyrics || isShowingQueue {
                middleStage(presentation: presentation)
                    .frame(height: middleStageHeight)
                    .transition(.opacity)
            }

            headerRow(presentation: presentation)
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 12)
        .frame(width: panelWidth)
        .environment(\.colorScheme, effectivePopoverScheme)
        .task(id: artworkTaskIdentifier(for: presentation)) {
            guard lifecycle.isPresented else { return }
            await loadArtwork(for: presentation)
        }
        .onChange(of: lifecycle.isPresented, initial: true) { _, presented in
            if presented {
                syncMenuBarLyricsSurface(active: showsLyrics)
            } else {
                hoverCollapseTask?.cancel()
                hoverCollapseTask = nil
                transportFadeTask?.cancel()
                transportFadeTask = nil
                isHoveringRightControls = false
                expandedRightControl = .none
                isNextButtonHidden = false
                isPlayButtonHidden = false
                isPreviousButtonHidden = false
                isDraggingProgress = false
                isShowingQueue = false
                LyricsSurfaceManager.shared.deactivate(role: .menuBar)
            }
        }
        .onChange(of: isAnyRightControlExpanded) { _, expanded in
            updateStaggeredTransportVisibility(hidden: expanded)
        }
        .onChange(of: showsLyrics) { _, active in
            guard lifecycle.isPresented else { return }
            syncMenuBarLyricsSurface(active: active)
        }
        .onChange(of: presentation.lyricsIdentity) { _, _ in
            guard lifecycle.isPresented, showsLyrics else { return }
            applyMenuBarLyricsConfiguration()
        }
        .onChange(of: lifecycle.menuBarColorScheme) { _, _ in
            guard lifecycle.isPresented, showsLyrics else { return }
            applyMenuBarLyricsConfiguration()
        }
        .onChange(of: colorScheme) { _, _ in
            guard lifecycle.isPresented, showsLyrics else { return }
            applyMenuBarLyricsConfiguration()
        }
        .onChange(of: themeStore.themeGeneration) { _, _ in
            guard lifecycle.isPresented, showsLyrics else { return }
            applyMenuBarLyricsConfiguration()
        }
        .onChange(of: themeStore.accentNSColor) { _, _ in
            guard lifecycle.isPresented, showsLyrics else { return }
            applyMenuBarLyricsConfiguration()
        }
        .onDisappear {
            hoverCollapseTask?.cancel()
            hoverCollapseTask = nil
            transportFadeTask?.cancel()
            transportFadeTask = nil
            LyricsSurfaceManager.shared.deactivate(role: .menuBar)
        }
    }

    // MARK: - Header: Artwork, Marquee Title/Artist, Clear Glass Like & Main Window Buttons

    private func headerRow(presentation: NowPlayingPresentation) -> some View {
        let shouldScrollText = lifecycle.isPresented && presentation.isPlaying
        let artistDisplay = presentation.artist.isEmpty
            ? NSLocalizedString("library.unknown_artist", comment: "")
            : presentation.artist

        return HStack(spacing: 10) {
            artworkThumbnail(presentation: presentation)

            VStack(alignment: .leading, spacing: 3) {
                if presentation.hasTrack {
                    SeamlessMarqueeText(
                        text: presentation.title,
                        fontSize: 13.5,
                        fontWeight: .semibold,
                        color: tintedPrimaryTextColor,
                        gap: 28,
                        speed: 22,
                        pauseDuration: 3.0,
                        shouldAnimate: shouldScrollText,
                        enablesContentTransition: true
                    )

                    SeamlessMarqueeText(
                        text: artistDisplay,
                        fontSize: 11.5,
                        fontWeight: .regular,
                        color: ColorRenderingAdapter.makeSwiftUIColor(plusBlendTextColors.secondary),
                        gap: 28,
                        speed: 22,
                        pauseDuration: 3.0,
                        shouldAnimate: shouldScrollText,
                        enablesContentTransition: true,
                        blendMode: effectivePopoverScheme == .dark ? .plusLighter : .plusDarker
                    )
                } else {
                    Text(LocalizedStringKey(presentation.emptyTitleKey))
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Text(LocalizedStringKey(presentation.source.localizedTitleKey))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                if let localTrack = presentation.localTrack {
                    likeButton(for: localTrack)
                }

                Button {
                    onDismissPopover()
                    onOpenMainWindow()
                } label: {
                    Image(systemName: "macwindow")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(neutralIconColor)
                        .frame(width: 28, height: 28)
                        .contentShape(Capsule())
                        .glassEffect(.clear.interactive(motionPolicy != .disabled), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("打开主窗口")
                .accessibilityLabel("打开主窗口")
            }
        }
    }

    private func artworkThumbnail(presentation: NowPlayingPresentation) -> some View {
        ZStack {
            if let artworkImage {
                Image(nsImage: artworkImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .transition(.opacity)
            } else {
                ArtworkPlaceholderView(size: 44, cornerRadius: 9, iconSize: 17)
            }
        }
        .frame(width: 44, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .id(artworkTaskKey(for: presentation))
        .motionAnimation(.contentReplacement, value: artworkTaskKey(for: presentation))
    }

    private func likeButton(for track: Track) -> some View {
        let isLiked = trackActions.likeState(track.id) == .liked

        return Button {
            let nextState: ManualLikeState = isLiked ? .none : .liked
            likeBounceTrigger += 1
            Task {
                await trackActions.setLikeState?(nextState, track.id)
            }
        } label: {
            Image(systemName: isLiked ? "heart.fill" : "heart")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(isLiked ? complementaryControlColor : neutralIconColor)
                .symbolEffect(.bounce, value: likeBounceTrigger)
                .frame(width: 28, height: 28)
                .contentShape(Capsule())
                .glassEffect(
                    isLiked
                        ? .clear.tint(complementaryControlColor.opacity(0.24)).interactive(motionPolicy != .disabled)
                        : .clear.interactive(motionPolicy != .disabled),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
        .motionAnimation(.emphasis, value: isLiked)
        .help(isLiked ? "取消喜欢" : "喜欢")
        .accessibilityLabel(isLiked ? "取消喜欢" : "喜欢")
    }

    // MARK: - Middle Stage: Embedded MelismaKit Lyrics (plusLighter) <-> Playback Queue

    private func middleStage(presentation: NowPlayingPresentation) -> some View {
        ZStack {
            lyricsStage(presentation: presentation)
                .opacity(isShowingQueue ? 0 : 1)
                .allowsHitTesting(!isShowingQueue)
                .accessibilityHidden(isShowingQueue)

            if isShowingQueue {
                queueStage(presentation: presentation)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            // Pure full-opacity native ultra-thin material with zero tint overlay so the
            // lyrics stage stays crisp, luminous, and free of muddy alpha-blended wash.
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.ultraThinMaterial)
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .motionAnimation(.navigation, value: isShowingQueue)
    }

    @ViewBuilder
    private func lyricsStage(presentation: NowPlayingPresentation) -> some View {
        let _ = NativeLyricsSurfaceManager.shared.documentPublication.revision
        if !presentation.hasTrack {
            VStack(spacing: 6) {
                Image(systemName: "music.note")
                    .font(.system(size: 18, weight: .regular))
                    .foregroundStyle(.tertiary)
                Text(LocalizedStringKey(presentation.emptyTitleKey))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !LyricsSurfaceManager.shared.hasPlaybackLyrics {
            VStack(spacing: 6) {
                Image(systemName: "quote.bubble")
                    .font(.system(size: 17, weight: .regular))
                    .foregroundStyle(.tertiary)
                Text(presentation.externalLyricsStatusMessage ?? "暂无歌词")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if lifecycle.isPresented && showsLyrics {
            NativeLyricsViewRepresentable(
                surface: NativeLyricsSurfaceManager.shared.surface(for: .menuBar)
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .compositingGroup()
            .blendMode(effectivePopoverScheme == .dark ? .plusLighter : .plusDarker)
        } else {
            Color.clear
        }
    }

    private func queueStage(presentation: NowPlayingPresentation) -> some View {
        let tracks = presentation.source == .local ? playerVM.currentQueueTracks : []
        let currentIndex = presentation.source == .local ? playerVM.currentQueueDisplayIndex : nil

        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("播放队列")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)

                if !tracks.isEmpty {
                    Text("\(tracks.count) 首")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    setQueueShown(false)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭播放队列")
            }
            .padding(.horizontal, 12)
            .padding(.top, 9)
            .padding(.bottom, 6)

            if presentation.source.isExternal {
                VStack(spacing: 6) {
                    Image(systemName: "music.note.list")
                        .font(.system(size: 17))
                        .foregroundStyle(.tertiary)
                    Text("外部播放由来源应用管理队列")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if tracks.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "music.note.list")
                        .font(.system(size: 17))
                        .foregroundStyle(.tertiary)
                    Text("当前队列为空")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: 3) {
                            ForEach(tracks.indices, id: \.self) { index in
                                let track = tracks[index]
                                MenuBarQueueRow(
                                    trackID: track.id,
                                    title: track.title,
                                    artist: track.artist,
                                    revision: playerVM.queueRevision,
                                    isCurrent: index == currentIndex,
                                    accentColor: complementaryControlColor,
                                    primaryTextColor: tintedPrimaryTextColor,
                                    secondaryTextColor: ColorRenderingAdapter.makeSwiftUIColor(popoverSemantic.appForeground.secondary)
                                )
                                .id(index)
                                .onTapGesture {
                                    playbackCoordinator.playTrackFromQueue(at: index, expectedTrackID: track.id)
                                }
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.bottom, 8)
                        .scrollbarContentInset(0)
                    }
                    .scrollbarViewport()
                    .onAppear {
                        if let currentIndex, tracks.indices.contains(currentIndex) {
                            proxy.scrollTo(currentIndex, anchor: .center)
                        }
                    }
                    .onChange(of: currentIndex) { _, nextIndex in
                        if let nextIndex, tracks.indices.contains(nextIndex) {
                            withAnimation(controlAnimation) {
                                proxy.scrollTo(nextIndex, anchor: .center)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Single Unified Controls Row
    // Left: MelismaKit Prev / Play-Pause (larger) / Next with balanced spacing & right-to-left staggered fade.
    // Right (right-aligned): [Play Order Capsule] [Queue Button] [Playback Source Capsule].

    private func controlsRow(presentation: NowPlayingPresentation) -> some View {
        let isModeEnabled = presentation.isPlaybackModeControlEnabled && presentation.hasTrack
        let expandedOrderWidth = presentation.source.isExternal ? expandedExternalModeWidth : expandedLocalModeWidth
        let availableSources: [PlaybackSource] = settings.enableSystemNowPlayingMode
            ? PlaybackSource.allCases
            : [.local, .appleMusic]
        let expandedSourceWidth: CGFloat = availableSources.count >= 3 ? 178 : 138

        let isOrderExpanded = expandedRightControl == .playOrder
        let isSourceExpanded = expandedRightControl == .playbackSource
        let orderWidth = isOrderExpanded ? expandedOrderWidth : collapsedPillWidth
        let sourceWidth = isSourceExpanded ? expandedSourceWidth : collapsedPillWidth
        let transportMetrics = ControlMetrics(hitSize: 28, playSymbolSize: 22, skipSymbolSize: 27)

        return ZStack(alignment: .trailing) {
            // Left: MelismaKit transport buttons fading out sequentially right-to-left (no scale, no offset)
            HStack {
                HStack(spacing: 9) {
                    AnimatedMediaControlButton(
                        kind: .skip(.previous),
                        enabled: presentation.isControlEnabled && presentation.hasTrack,
                        metrics: transportMetrics,
                        color: controlPrimaryColor,
                        disabledColor: controlDisabledColor,
                        action: { playbackCoordinator.previous() }
                    )
                    .opacity(isPreviousButtonHidden ? 0 : 1)
                    .allowsHitTesting(!isPreviousButtonHidden)
                    .accessibilityHidden(isPreviousButtonHidden)
                    .motionAnimation(.microInteraction, value: isPreviousButtonHidden)

                    AnimatedMediaControlButton(
                        kind: .playPause(isPlaying: presentation.isPlaying),
                        enabled: presentation.isControlEnabled,
                        metrics: transportMetrics,
                        color: controlPrimaryColor,
                        disabledColor: controlDisabledColor,
                        action: { playbackCoordinator.playPause() }
                    )
                    .opacity(isPlayButtonHidden ? 0 : 1)
                    .allowsHitTesting(!isPlayButtonHidden)
                    .accessibilityHidden(isPlayButtonHidden)
                    .motionAnimation(.microInteraction, value: isPlayButtonHidden)

                    AnimatedMediaControlButton(
                        kind: .skip(.next),
                        enabled: presentation.isControlEnabled && presentation.hasTrack,
                        metrics: transportMetrics,
                        color: controlPrimaryColor,
                        disabledColor: controlDisabledColor,
                        action: { playbackCoordinator.next() }
                    )
                    .opacity(isNextButtonHidden ? 0 : 1)
                    .allowsHitTesting(!isNextButtonHidden)
                    .accessibilityHidden(isNextButtonHidden)
                    .motionAnimation(.microInteraction, value: isNextButtonHidden)
                }

                Spacer(minLength: 0)
            }

            // Right: [Play Order] [Playback Source] [Queue (clear glass, far bottom-right)]
            HStack(spacing: 5) {
                playOrderCapsule(
                    presentation: presentation,
                    isEnabled: isModeEnabled,
                    isExpanded: isOrderExpanded,
                    expandedWidth: expandedOrderWidth
                )
                .frame(width: orderWidth, height: controlPillHeight, alignment: .trailing)
                .contentShape(Capsule())
                .onChange(of: isModeEnabled) { _, enabled in
                    if !enabled && expandedRightControl == .playOrder {
                        collapseRightControlImmediately()
                    }
                }

                MenuBarPlaybackSourceSlider(
                    sources: availableSources,
                    selection: playbackCoordinator.activeSource,
                    isExpanded: isSourceExpanded,
                    expansionWidths: collapsedPillWidth...expandedSourceWidth,
                    selectedColor: controlPrimaryColor,
                    unselectedColor: controlPrimaryColor.opacity(0.62),
                    pillTintColor: themeStore.usesFallbackThemeColor ? nil : accentColor,
                    onExpandRequest: {
                        expandRightControl(.playbackSource, isEnabled: true)
                    },
                    onDragStateChanged: handleRightControlDragChanged,
                    onSelect: { source in
                        playbackCoordinator.setActiveSource(source)
                    }
                )
                .frame(width: sourceWidth, height: controlPillHeight, alignment: .trailing)
                .contentShape(Capsule())

                queueToggleButton
            }
            .motionAnimation(elasticCapsuleSpec, value: expandedRightControl)
            .padding(hoverMargin)
            .contentShape(Rectangle())
            .onHover(perform: handleHoverChange)
            .padding(-hoverMargin)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 36)
    }

    private func updateStaggeredTransportVisibility(hidden: Bool) {
        transportFadeTask?.cancel()
        transportFadeTask = nil

        if motionPolicy == .disabled {
            isNextButtonHidden = hidden
            isPlayButtonHidden = hidden
            isPreviousButtonHidden = hidden
            return
        }

        if hidden {
            // Disappear right-to-left: Next -> Play/Pause -> Previous
            isNextButtonHidden = true
            transportFadeTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(45))
                guard !Task.isCancelled else { return }
                isPlayButtonHidden = true
                try? await Task.sleep(for: .milliseconds(45))
                guard !Task.isCancelled else { return }
                isPreviousButtonHidden = true
            }
        } else {
            // Reappear left-to-right behind the retreating capsule: Previous -> Play/Pause -> Next
            isPreviousButtonHidden = false
            transportFadeTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(45))
                guard !Task.isCancelled else { return }
                isPlayButtonHidden = false
                try? await Task.sleep(for: .milliseconds(45))
                guard !Task.isCancelled else { return }
                isNextButtonHidden = false
            }
        }
    }

    private var queueToggleButton: some View {
        Button {
            setQueueShown(!isShowingQueue)
        } label: {
            Image(systemName: "list.bullet")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isShowingQueue ? complementaryControlColor : neutralIconColor)
                .frame(width: queueButtonWidth, height: controlPillHeight)
                .contentShape(Capsule())
                .glassEffect(
                    isShowingQueue
                        ? .clear.tint(complementaryControlColor.opacity(0.24)).interactive(motionPolicy != .disabled)
                        : .clear.interactive(motionPolicy != .disabled),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
        .motionAnimation(.control, value: isShowingQueue)
        .help("播放队列")
        .accessibilityLabel("播放队列")
    }

    @ViewBuilder
    private func playOrderCapsule(
        presentation: NowPlayingPresentation,
        isEnabled: Bool,
        isExpanded: Bool,
        expandedWidth: CGFloat
    ) -> some View {
        switch presentation.source {
        case .local:
            let currentMode = presentation.localPlaybackOrderMode ?? settings.playbackOrderMode
            PlaybackModeSlider(
                mode: currentMode,
                isEnabled: isEnabled,
                isExpanded: isExpanded,
                expansionWidths: collapsedPillWidth...expandedWidth,
                isolatesGeometryAnimation: false,
                iconSize: 12,
                selectedColor: controlPrimaryColor,
                unselectedColor: controlPrimaryColor.opacity(0.62),
                pillTintColor: themeStore.usesFallbackThemeColor ? nil : accentColor,
                usesGlassKnob: true,
                expandAlignment: .trailing,
                onDragStateChanged: handleRightControlDragChanged,
                scale: 1.0,
                onModeChange: { mode in
                    playbackCoordinator.setPlaybackOrderMode(mode)
                },
                onCurrentModeRetap: { _ in
                    if !isExpanded {
                        expandRightControl(.playOrder, isEnabled: isEnabled)
                    }
                }
            )
        case .appleMusic, .systemNowPlaying:
            AppleMusicPlaybackModeSlider(
                mode: presentation.appleMusicPlaybackMode ?? .sequence,
                isEnabled: isEnabled,
                isExpanded: isExpanded,
                expansionWidths: collapsedPillWidth...expandedWidth,
                isolatesGeometryAnimation: false,
                iconSize: 12,
                selectedColor: controlPrimaryColor,
                unselectedColor: controlPrimaryColor.opacity(0.62),
                pillTintColor: themeStore.usesFallbackThemeColor ? nil : accentColor,
                usesGlassKnob: true,
                expandAlignment: .trailing,
                onDragStateChanged: handleRightControlDragChanged,
                scale: 1.0,
                onModeChange: { mode in
                    playbackCoordinator.setAppleMusicPlaybackMode(mode)
                },
                onCurrentModeRetap: { _ in
                    if !isExpanded {
                        expandRightControl(.playOrder, isEnabled: isEnabled)
                    }
                }
            )
        }
    }

    private func expandRightControl(_ target: ExpandedRightControl, isEnabled: Bool) {
        guard isEnabled else { return }
        hoverCollapseTask?.cancel()
        hoverCollapseTask = nil
        isHoveringRightControls = true
        expandedRightControl = target
    }

    /// Click-to-expand only: hovering a collapsed capsule never opens it.
    private func handleHoverChange(_ hovering: Bool) {
        isHoveringRightControls = hovering
        updateHoverCollapse()
    }

    private func handleRightControlDragChanged(_ dragging: Bool) {
        isDraggingRightControl = dragging
        updateHoverCollapse()
    }

    private func updateHoverCollapse() {
        hoverCollapseTask?.cancel()
        hoverCollapseTask = nil
        guard expandedRightControl != .none, !isHoveringRightControls, !isDraggingRightControl else { return }
        hoverCollapseTask = Task { @MainActor in
            try? await Task.sleep(for: hoverGrace)
            guard !Task.isCancelled else { return }
            expandedRightControl = .none
        }
    }

    private func collapseRightControlImmediately() {
        hoverCollapseTask?.cancel()
        hoverCollapseTask = nil
        isHoveringRightControls = false
        isDraggingRightControl = false
        if expandedRightControl != .none {
            expandedRightControl = .none
        }
    }

    // MARK: - MelismaKit Popover Lyrics Lifecycle

    private func setQueueShown(_ shown: Bool) {
        // Without the lyrics area the queue changes the panel's height, which AppKit applies
        // at once. Animating the layout inside it would make the controls drift.
        withAnimation(lifecycle.hidesLyrics ? nil : controlAnimation) {
            isShowingQueue = shown
        }
    }

    private func syncMenuBarLyricsSurface(active: Bool) {
        if active {
            applyMenuBarLyricsConfiguration()
            NativeLyricsSurfaceManager.shared.setSeekHandler({ [weak playbackCoordinator] seekTime in
                playbackCoordinator?.seek(to: seekTime)
            }, for: .menuBar)
            LyricsSurfaceManager.shared.activate(role: .menuBar)
        } else {
            LyricsSurfaceManager.shared.deactivate(role: .menuBar)
        }
    }

    private func applyMenuBarLyricsConfiguration() {
        let presentation = playbackCoordinator.stablePresentation
        let config = NativeLyricsConfigurationMapper.makeMenuBarPopoverConfiguration(
            settings: settings,
            palette: themeStore.palette,
            semanticPalette: popoverSemantic,
            playbackSource: presentation.source,
            lyricsTimeOffsetMs: presentation.source.isExternal
                ? presentation.externalLyricsTimeOffsetMs ?? 0 : presentation.localLyricsTimeOffsetMs,
            isDarkAppearance: effectivePopoverScheme == .dark
        )
        NativeLyricsSurfaceManager.shared.applyConfiguration(config, for: .menuBar)
    }

    // MARK: - Artwork Loading

    private func artworkTaskIdentifier(for presentation: NowPlayingPresentation) -> String {
        "\(lifecycle.presentationGeneration)-\(lifecycle.isPresented)-\(artworkTaskKey(for: presentation))"
    }

    private func artworkTaskKey(for presentation: NowPlayingPresentation) -> String {
        if presentation.source == .local,
           let sourceKey = presentation.localArtworkSourceKey {
            return "menubar-local-\(sourceKey)"
        }
        let identity = presentation.artworkIdentity
            ?? presentation.lyricsIdentity
            ?? presentation.localTrack?.id.uuidString
            ?? "none"
        return "menubar-\(identity)-\(ArtworkDataFingerprint.sampledString(for: presentation.artworkData))"
    }

    private func loadArtwork(for presentation: NowPlayingPresentation) async {
        if presentation.source == .local,
           let source = presentation.localDisplayArtworkSource {
            let image = await cacheServices.trackArtworkCache.thumbnail(for: source)
            guard !Task.isCancelled else { return }
            if let image {
                artworkImage = image
            } else if !presentation.isArtworkLoading {
                artworkImage = nil
            }
            return
        }

        guard let artworkData = presentation.artworkData, !artworkData.isEmpty else {
            if !presentation.hasTrack || !presentation.isArtworkLoading {
                artworkImage = nil
            }
            return
        }

        let snapshot = await ArtworkAssetStore.shared.snapshotMetadata(
            trackID: presentation.artworkDisplayTrackID
                ?? presentation.displayTrackID
                ?? presentation.localTrack?.id
                ?? Self.externalArtworkCacheTrackID,
            artworkData: artworkData
        )
        guard !Task.isCancelled else { return }
        if let image = snapshot?.thumbnailImage ?? snapshot?.fullImage {
            artworkImage = image
        } else if !presentation.isArtworkLoading {
            artworkImage = nil
        }
    }
}

// MARK: - Hover-Expanding Playback Source Capsule Slider

private struct MenuBarPlaybackSourceSlider: View {
    let sources: [PlaybackSource]
    let selection: PlaybackSource
    let isExpanded: Bool
    let expansionWidths: ClosedRange<CGFloat>
    let selectedColor: Color
    let unselectedColor: Color
    let pillTintColor: Color?
    let onExpandRequest: () -> Void
    let onDragStateChanged: (Bool) -> Void
    let onSelect: (PlaybackSource) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.motionTokens) private var motionTokens
    @Environment(\.motionPolicy) private var configuredMotionPolicy

    @State private var isDragging = false
    @State private var dragStartOffset: CGFloat?
    @State private var dragStartIndex: Int = 0
    @State private var dragTranslation: CGFloat = 0
    @State private var optimisticIndex: Int?

    private var motionPolicy: MotionPolicy {
        configuredMotionPolicy.resolving(accessibilityReduceMotion: reduceMotion)
    }

    private var selectedIndex: Int {
        sources.firstIndex(of: selection) ?? 0
    }

    private var effectiveSelectedIndex: Int {
        if let optimisticIndex, sources.indices.contains(optimisticIndex) {
            return optimisticIndex
        }
        return selectedIndex
    }

    private func intentTargetIndex(
        startIndex: Int,
        originOffset: CGFloat,
        baseThumbWidth: CGFloat,
        translation: CGFloat,
        predictedTranslation: CGFloat,
        maxOffset: CGFloat,
        layout: (widths: [CGFloat], offsets: [CGFloat])
    ) -> Int {
        guard sources.count > 1 else { return startIndex }
        let velocityLead = (predictedTranslation - translation) * 0.28
        let projectedOffset = min(max(0, originOffset + translation + velocityLead), maxOffset)
        var target = segmentIndex(atCenterX: projectedOffset + baseThumbWidth * 0.5, layout: layout)

        let reversedBack = (translation > 0 && velocityLead < -12) || (translation < 0 && velocityLead > 12)
        if target == startIndex && !reversedBack {
            if translation >= 8 || predictedTranslation >= 18 {
                target = min(sources.count - 1, startIndex + 1)
            } else if translation <= -8 || predictedTranslation <= -18 {
                target = max(0, startIndex - 1)
            }
        }
        return target
    }

    private func symbol(for source: PlaybackSource) -> String {
        switch source {
        case .local:
            return "music.note.house"
        case .appleMusic:
            return "music.note"
        case .systemNowPlaying:
            return "dot.radiowaves.left.and.right"
        }
    }

    /// Natural proportional weights so "本地" and "其他" stay compact and give
    /// "Apple Music" ample room without truncation.
    private func weight(for source: PlaybackSource) -> CGFloat {
        switch source {
        case .local:
            return 42
        case .appleMusic:
            return 90
        case .systemNowPlaying:
            return 42
        }
    }

    private func expandedSegmentLayout(totalInnerWidth: CGFloat) -> (widths: [CGFloat], offsets: [CGFloat]) {
        let rawWeights = sources.map(weight(for:))
        let weightSum = max(1, rawWeights.reduce(0, +))
        let widths = rawWeights.map { totalInnerWidth * ($0 / weightSum) }
        var offsets: [CGFloat] = []
        var cursor: CGFloat = 0
        for w in widths {
            offsets.append(cursor)
            cursor += w
        }
        return (widths, offsets)
    }

    private func segmentIndex(atCenterX centerX: CGFloat, layout: (widths: [CGFloat], offsets: [CGFloat])) -> Int {
        guard !sources.isEmpty else { return 0 }
        for idx in sources.indices {
            let start = layout.offsets[idx]
            let end = start + layout.widths[idx]
            if centerX < end || idx == sources.count - 1 {
                return idx
            }
        }
        return max(0, sources.count - 1)
    }

    var body: some View {
        MiniPlayerInterpolatedContent(
            isExpanded ? 1 : 0,
            clampsFraction: true,
            isolatesGeometryAnimation: false
        ) { phase in
            GeometryReader { geometry in
                let clampedPhase = min(1, max(0, phase))
                let expandedInset: CGFloat = 2.5
                let inset: CGFloat = expandedInset * clampedPhase
                let trackOpacity: Double = Double(min(1, clampedPhase / 0.55))

                let collapsedWidth = expansionWidths.lowerBound
                let expandedWidth = expansionWidths.upperBound
                let width = collapsedWidth + (expandedWidth - collapsedWidth) * clampedPhase
                let totalWidth = max(0, width - inset * 2)
                let collapsedSegmentWidth = max(0, collapsedWidth)
                let expandedInnerWidth = max(0, expandedWidth - expandedInset * 2)
                let layout = expandedSegmentLayout(totalInnerWidth: expandedInnerWidth)
                let positionProgress = clampedPhase

                let activeIndex = effectiveSelectedIndex
                let activeSource = sources.indices.contains(activeIndex) ? sources[activeIndex] : selection
                let selectedExpandedWidth = layout.widths.indices.contains(activeIndex)
                    ? layout.widths[activeIndex]
                    : collapsedSegmentWidth
                let selectedExpandedOffset = layout.offsets.indices.contains(activeIndex)
                    ? layout.offsets[activeIndex]
                    : 0
                let baseKnobWidth = min(
                    totalWidth,
                    max(0, collapsedSegmentWidth + (selectedExpandedWidth - collapsedSegmentWidth) * clampedPhase)
                )
                let baseKnobOffset = min(
                    max(0, selectedExpandedOffset * positionProgress),
                    max(0, totalWidth - baseKnobWidth)
                )

                let activeDragOffset: CGFloat? = (isDragging && isExpanded)
                    ? min(max(0, (dragStartOffset ?? baseKnobOffset) + dragTranslation), max(0, totalWidth - baseKnobWidth))
                    : nil
                let knobWidth: CGFloat = {
                    guard let dragOffset = activeDragOffset else { return baseKnobWidth }
                    let hoverIndex = segmentIndex(atCenterX: dragOffset + baseKnobWidth * 0.5, layout: layout)
                    let hoveredW = layout.widths.indices.contains(hoverIndex) ? layout.widths[hoverIndex] : baseKnobWidth
                    return min(totalWidth, hoveredW)
                }()
                let knobOffset: CGFloat = {
                    guard let dragOffset = activeDragOffset else { return baseKnobOffset }
                    return min(max(0, dragOffset), max(0, totalWidth - knobWidth))
                }()

                let reveal = min(1, max(0, (clampedPhase - 0.14) / 0.60))
                let secondaryOpacity = reveal * reveal * (3 - 2 * reveal)
                let labelOpacity = min(1, max(0, (clampedPhase - 0.35) / 0.50))

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(.ultraThinMaterial)
                        .opacity(trackOpacity)
                        .allowsHitTesting(false)

                    Capsule()
                        .fill(trackFill)
                        .compositingGroup()
                        .blendMode(colorScheme == .dark ? .plusLighter : .plusDarker)
                        .opacity(trackOpacity)
                        .allowsHitTesting(false)

                    Color.clear
                        .frame(width: knobWidth, height: max(1, geometry.size.height - inset * 2))
                        .glassEffect(
                            pillTintColor.map { .clear.tint($0.opacity(0.10)) } ?? .clear,
                            in: Capsule()
                        )
                        .offset(x: knobOffset + inset)
                        .allowsHitTesting(false)
                        .motionAnimation(
                            motionTokens[.control],
                            value: activeIndex,
                            enabled: motionPolicy != .disabled && !isDragging
                        )

                    ZStack(alignment: .leading) {
                        ForEach(Array(sources.enumerated()), id: \.element.id) { index, source in
                            let isSelected = source == activeSource
                            let targetSegWidth = layout.widths.indices.contains(index) ? layout.widths[index] : collapsedSegmentWidth
                            let targetSegOffset = layout.offsets.indices.contains(index) ? layout.offsets[index] : 0
                            let segWidth = min(
                                totalWidth,
                                max(0, collapsedSegmentWidth + (targetSegWidth - collapsedSegmentWidth) * clampedPhase)
                            )
                            Button {
                                guard isExpanded else {
                                    onExpandRequest()
                                    return
                                }
                                let snap = motionPolicy.animation(for: motionTokens[.control])
                                withAnimation(snap) {
                                    optimisticIndex = index
                                }
                                onSelect(source)
                            } label: {
                                ZStack {
                                    Image(systemName: symbol(for: source))
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(isSelected ? selectedColor : unselectedColor)
                                        .opacity(isSelected ? Double(1 - labelOpacity) : 0)

                                    Text(LocalizedStringKey(source.localizedTitleKey))
                                        .font(.system(size: 11, weight: .semibold))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.84)
                                        .padding(.horizontal, 2)
                                        .foregroundStyle(isSelected ? selectedColor : unselectedColor)
                                        .opacity(Double(labelOpacity))
                                }
                                .frame(width: segWidth, height: max(1, geometry.size.height - inset * 2))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .offset(x: targetSegOffset * positionProgress)
                            .opacity(isSelected ? 1 : Double(secondaryOpacity))
                            .allowsHitTesting(isSelected || (isExpanded && clampedPhase >= 0.72))
                            .accessibilityHidden(!isSelected && (!isExpanded || clampedPhase < 0.72))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, inset)
                    .clipShape(Capsule())
                }
                .frame(width: width, height: geometry.size.height, alignment: .leading)
                .contentShape(Capsule())
                .highPriorityGesture(
                    DragGesture(minimumDistance: 4)
                        .onChanged { value in
                            guard isExpanded, clampedPhase >= 0.72 else { return }
                            if !isDragging {
                                isDragging = true
                                onDragStateChanged(true)
                                let thumbCenter = baseKnobOffset + inset + baseKnobWidth * 0.5
                                if abs(value.startLocation.x - thumbCenter) <= baseKnobWidth * 0.75 {
                                    dragStartOffset = baseKnobOffset
                                    dragStartIndex = activeIndex
                                } else {
                                    let jumpOffset = min(
                                        max(0, value.startLocation.x - inset - baseKnobWidth * 0.5),
                                        max(0, totalWidth - baseKnobWidth)
                                    )
                                    dragStartOffset = jumpOffset
                                    dragStartIndex = segmentIndex(atCenterX: jumpOffset + baseKnobWidth * 0.5, layout: layout)
                                }
                            }
                            dragTranslation = value.translation.width
                        }
                        .onEnded { value in
                            guard isDragging else { return }
                            let origin = dragStartOffset ?? baseKnobOffset
                            let targetIndex = intentTargetIndex(
                                startIndex: dragStartIndex,
                                originOffset: origin,
                                baseThumbWidth: baseKnobWidth,
                                translation: value.translation.width,
                                predictedTranslation: value.predictedEndTranslation.width,
                                maxOffset: max(0, totalWidth - baseKnobWidth),
                                layout: layout
                            )
                            let snap = motionPolicy.animation(for: motionTokens[.control])
                            let commitUpdate = {
                                optimisticIndex = targetIndex
                                dragStartOffset = nil
                                dragTranslation = 0
                                isDragging = false
                            }
                            if motionPolicy == .disabled {
                                var tx = Transaction()
                                tx.disablesAnimations = true
                                withTransaction(tx, commitUpdate)
                            } else {
                                withAnimation(snap, commitUpdate)
                            }
                            onDragStateChanged(false)
                            if sources.indices.contains(targetIndex) {
                                let targetSource = sources[targetIndex]
                                if targetSource != selection {
                                    onSelect(targetSource)
                                }
                            }
                        }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
            }
        }
        .onChange(of: isExpanded) { _, expanded in
            guard !expanded else { return }
            if isDragging {
                onDragStateChanged(false)
            }
            isDragging = false
            dragStartOffset = nil
            dragTranslation = 0
        }
        .onChange(of: selection) { _, _ in
            optimisticIndex = nil
        }
        .help(LocalizedStringKey("playback.source.help"))
    }

    private var trackFill: Color {
        if let pillTintColor {
            return pillTintColor.opacity(0.12)
        }
        return Color.secondary.opacity(0.2)
    }
}

// MARK: - Isolated Progress Reader (NumericTimeText + Hover Thickening)

private struct MenuBarProgressRow: View {
    @Environment(PlaybackCoordinator.self) private var playbackCoordinator

    @Binding var isDragging: Bool
    @Binding var dragTime: Double
    let fillColor: Color
    let trackColor: Color
    let timeColor: Color
    let timeBlendMode: BlendMode

    @State private var isHovering = false

    private var barHeight: CGFloat {
        if isDragging { return 9.5 }
        if isHovering { return 8.5 }
        return 4.0
    }

    var body: some View {
        let presentation = playbackCoordinator.presentation
        let progress = playbackCoordinator.playbackProgress
        let duration = max(0, progress.duration > 0 ? progress.duration : presentation.duration)
        let displayedTime = isDragging ? dragTime : min(duration, max(0, progress.currentTime))
        let remainingTime = duration > 0 ? max(0, duration - displayedTime) : 0
        let fraction = duration > 0 ? min(1, max(0, displayedTime / duration)) : 0
        let isSeekEnabled = presentation.isSeekEnabled && duration > 0

        VStack(spacing: 4) {
            GeometryReader { geometry in
                let width = max(1, geometry.size.width)

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(trackColor)
                        .frame(height: barHeight)

                    Capsule()
                        .fill(fillColor)
                        .frame(width: max(barHeight, width * CGFloat(fraction)), height: barHeight)
                        .opacity(fraction > 0 ? 1 : 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                .contentShape(Rectangle())
                .onHover { hovering in
                    isHovering = hovering && isSeekEnabled
                }
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard isSeekEnabled else { return }
                            let nextFraction = min(1, max(0, value.location.x / width))
                            let nextTime = Double(nextFraction) * duration
                            if !isDragging {
                                isDragging = true
                                LyricsSurfaceManager.shared.beginPlaybackTimePreview(
                                    at: presentation.source.isExternal
                                        ? playbackCoordinator.liveLyricsTime
                                        : presentation.lyricsCurrentTime,
                                    isPlaying: presentation.effectiveLyricsIsPlaying
                                )
                            }
                            dragTime = nextTime
                            LyricsSurfaceManager.shared.updatePlaybackTimePreview(
                                playbackCoordinator.lyricsSeekPreviewTime(at: nextTime, from: presentation)
                            )
                        }
                        .onEnded { value in
                            guard isSeekEnabled else {
                                isDragging = false
                                return
                            }
                            let nextFraction = min(1, max(0, value.location.x / width))
                            let targetTime = Double(nextFraction) * duration
                            playbackCoordinator.seek(to: targetTime)
                            let live = playbackCoordinator.presentation
                            LyricsSurfaceManager.shared.endPlaybackTimePreview(
                                at: playbackCoordinator.lyricsSeekPreviewTime(at: targetTime, from: live),
                                isPlaying: live.lyricsPlaying(at: targetTime)
                            )
                            isDragging = false
                        }
                )
            }
            .frame(height: 16)
            .opacity(isSeekEnabled ? 1 : 0.48)
            .motionAnimation(.control, value: isHovering)
            .motionAnimation(.microInteraction, value: isDragging)

            HStack {
                NumericTimeText(
                    time: displayedTime,
                    fontSize: 10.5,
                    fontWeight: .medium,
                    color: timeColor,
                    enableTransition: !isDragging,
                    id: "menubar.progress.elapsed"
                )
                .blendMode(timeBlendMode)

                Spacer()

                NumericTimeText(
                    time: remainingTime,
                    fontSize: 10.5,
                    fontWeight: .medium,
                    color: timeColor,
                    enableTransition: !isDragging,
                    prefix: duration > 0 ? "-" : "",
                    id: "menubar.progress.remaining"
                )
                .blendMode(timeBlendMode)
            }
        }
    }
}

// MARK: - Compact Queue Row with Artwork

private struct MenuBarQueueRow: View {
    @Environment(LibraryThumbnails.self) private var thumbnails: LibraryThumbnails?
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme

    let trackID: UUID
    let title: String
    let artist: String
    let revision: Int
    let isCurrent: Bool
    let accentColor: Color
    let primaryTextColor: Color
    let secondaryTextColor: Color

    @State private var isHovering = false
    @State private var artworkImage: NSImage?

    private let artworkSize: CGFloat = 34

    var body: some View {
        HStack(spacing: 9) {
            ZStack {
                if let artworkImage {
                    Image(nsImage: artworkImage)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: artworkSize, height: artworkSize)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                } else {
                    ArtworkPlaceholderView(
                        size: artworkSize,
                        cornerRadius: 6,
                        iconSize: 13,
                        themeColor: isCurrent ? accentColor : nil
                    )
                }

                if isCurrent {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.black.opacity(0.36))
                        .frame(width: artworkSize, height: artworkSize)
                    Image(systemName: "waveform")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.white)
                }
            }
            .frame(width: artworkSize, height: artworkSize)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5, weight: isCurrent ? .semibold : .medium))
                    .foregroundStyle(isCurrent ? accentColor : primaryTextColor)
                    .lineLimit(1)

                Text(artist.isEmpty ? NSLocalizedString("library.unknown_artist", comment: "") : artist)
                    .font(.system(size: 11))
                    .foregroundStyle(secondaryTextColor)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, 8)
        // Text stops before the list's scroller.
        .padding(.trailing, 14)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(rowBackgroundColor)
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovering = hovering
        }
        .motionAnimation(.microInteraction, value: isHovering)
        .task(id: artworkTaskKey) {
            await loadArtwork()
        }
    }

    private var artworkTaskKey: String {
        "\(trackID.uuidString)-\(thumbnails?.revision ?? 0)"
    }

    private func loadArtwork() async {
        let cover = await thumbnails?.cover(ofTrack: trackID, pixelSize: Int((artworkSize * displayScale).rounded(.up)))
        guard !Task.isCancelled else { return }
        artworkImage = cover?.image
    }

    private var rowBackgroundColor: Color {
        if isCurrent {
            return accentColor.opacity(colorScheme == .dark ? 0.18 : 0.12)
        }
        if isHovering {
            return Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06)
        }
        return .clear
    }
}
