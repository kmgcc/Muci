//
//  HomeHeroView.swift
//  myPlayer2
//
//  Hero card for the Home page.
//  Blurred artwork backdrop with track info and play button.
//

import AppKit
import MotionKit
import SwiftUI

struct HomeHeroView: View {
    let track: Track
    let playbackCoordinator: PlaybackCoordinator
    var containerWidth: CGFloat = 700
    var mode: HomeLayoutMode = .wide
    var onSwitchTrack: (() -> Void)?

    @Environment(LibraryViewModel.self) private var libraryVM
    @Environment(LibraryCacheServices.self) private var cacheServices
    @Environment(\.colorScheme) private var colorScheme
    @Environment(AppSettings.self) private var appSettings

    @State private var coverImage: NSImage?
    @State private var heroBackdrop: HomeHeroBackdropArtifact?
    @State private var heroBackdropLayoutSize: CGSize = .zero
    /// The card size the backdrop renders for. It follows the layout size at
    /// most every `heroBackdropResizeInterval` and never while a render is in
    /// flight, so a drag shows real renders instead of only the final one.
    @State private var heroBackdropRenderSize: CGSize = .zero
    @State private var lastHeroBackdropSizeCommit: TimeInterval = 0
    @State private var isHeroBackdropSizeCommitScheduled = false
    @State private var isHeroBackdropRendering = false
    private static let heroBackdropResizeInterval: TimeInterval = 0.12
    @State private var heroArtworkChecksum: UInt64 = 0
    @State private var heroAnalysis: ArtworkColorAnalysis?
    @State private var isHovering = false
    @State private var trackDeletionRequest: TrackDeletionConfirmationRequest?

    @State private var regionFrames: [HomeHeroRegion: CGRect] = [:]
    @State private var regionDecisions: [HomeHeroRegion: LocalForegroundDecision] = [:]

    /// Cached hero palette. Invariant: equals `Self.makeHeroPalette(...)` for
    /// the most recent observed inputs. Recomputed only via the `.onChange`
    /// guards on `body`, NEVER inside body / computed properties — the
    /// factory is expensive (13+ semantic role colors per call) and the
    /// hero's foreground accessors are evaluated 10+ times per body run, so
    /// a per-body call would melt the CPU during live resize.
    @State private var heroPaletteCache: SemanticPalette = SemanticPaletteFactory.make(
        from: .neutralFallback,
        scheme: .light,
        userFallbackAccent: .systemBlue,
        useArtworkTint: false
    )

    /// Hero palette is derived from this hero card's own track artwork — it
    /// must NOT follow current playback when those differ. SemanticPaletteFactory
    /// is shared, but the analysis input is local.
    private var heroPalette: SemanticPalette { heroPaletteCache }

    private static func makeHeroPalette(
        analysis: ArtworkColorAnalysis?,
        scheme: ColorScheme,
        accentColor: Color,
        useArtworkTint: Bool
    ) -> SemanticPalette {
        SemanticPaletteFactory.make(
            from: analysis ?? .neutralFallback,
            scheme: scheme,
            userFallbackAccent: NSColor(accentColor),
            useArtworkTint: useArtworkTint && analysis != nil
        )
    }

    private func recomputeHeroPalette() {
        heroPaletteCache = Self.makeHeroPalette(
            analysis: heroAnalysis,
            scheme: colorScheme,
            accentColor: appSettings.accentColor,
            useArtworkTint: appSettings.globalArtworkTintEnabled
        )
    }

    private func polarity(for region: HomeHeroRegion) -> ArtworkForegroundPolarity {
        regionDecisions[region]?.polarity ?? .lightOnDarkBackground
    }

    private func textProfile(for region: HomeHeroRegion) -> PlusBlendTextForegroundProfile {
        heroPalette.plusBlendText.profile(for: polarity(for: region))
    }

    private var heroButtonForeground: Color {
        heroPalette.readabilityCandidates.profile(for: polarity(for: .actions)).iconForegroundColor
    }

    private var artworkDominantColor: NSColor {
        heroPalette.coverGradientDominant
    }

    @State private var trackToEdit: Track?
    @State private var isShowingDescriptionReader = false

    init(
        track: Track,
        playbackCoordinator: PlaybackCoordinator,
        containerWidth: CGFloat = 700,
        mode: HomeLayoutMode = .wide,
        onSwitchTrack: (() -> Void)? = nil
    ) {
        self.track = track
        self.playbackCoordinator = playbackCoordinator
        self.containerWidth = containerWidth
        self.mode = mode
        self.onSwitchTrack = onSwitchTrack
        // Runs on every parent update; keep it free of file-system probes.
        // `loadCoverImage` resolves the current key when the track changes.
        _coverImage = State(
            initialValue: HomeArtworkMemoryStore.shared.lastKnownHeroCover(for: track.id)
        )
    }

    private var baseHeroHeight: CGFloat {
        switch mode {
        case .wide:    return 320
        case .medium:  return 295
        case .compact: return 270
        case .narrow:  return 250
        }
    }

    private var heroHeight: CGFloat {
        guard mode == .wide else { return baseHeroHeight }

        // Keep the extra-wide Hero visually balanced instead of letting the
        // banner become an increasingly thin strip. The wide layout starts at
        // the existing 320 pt floor, then follows the card width until a
        // desktop-friendly ceiling is reached.
        return min(max(containerWidth / 3.05, baseHeroHeight), 520)
    }

    private var heroTopPadding: CGFloat {
        switch mode {
        case .wide:          return 36 + wideExpansion * 8
        case .medium:        return 36
        case .compact:       return 28
        case .narrow:        return 24
        }
    }

    private var titleFontSize: CGFloat {
        let extra = wideExpansion * 5
        switch mode {
        case .wide:    return 31 + extra
        case .medium:  return 27
        case .compact: return 23
        case .narrow:  return 20
        }
    }

    private var wideExpansion: CGFloat {
        guard mode == .wide else { return 0 }
        return min(max((containerWidth - 920) / 520, 0), 1)
    }

    private var heroButtonHeight: CGFloat {
        switch mode {
        case .wide:    return 36 + wideExpansion * 8
        case .medium:  return 36
        case .compact: return 34
        case .narrow:  return 32
        }
    }

    private var heroButtonHorizontalPadding: CGFloat {
        switch mode {
        case .wide:    return 16 + wideExpansion * 4
        case .medium:  return 16
        case .compact: return 14
        case .narrow:  return 13
        }
    }

    private var heroButtonIconSize: CGFloat {
        switch mode {
        case .wide:    return 12 + wideExpansion * 2
        case .medium:  return 12
        case .compact: return 11
        case .narrow:  return 10.5
        }
    }

    private var heroButtonTextSize: CGFloat {
        switch mode {
        case .wide:    return 13 + wideExpansion * 1.5
        case .medium:  return 13
        case .compact: return 12
        case .narrow:  return 12
        }
    }

    private var descriptionLineCount: Int {
        switch mode {
        case .wide:    return wideExpansion > 0.55 ? 8 : 7
        case .medium:  return 7
        case .compact: return 5
        case .narrow:  return 5
        }
    }

    private var descriptionFontSize: CGFloat {
        mode == .narrow ? 11.5 : 13
    }

    // Cache by the two possible font sizes (11.5 narrow, 13 other) to avoid
    // allocating NSLayoutManager on every body evaluation.
    private static var lineHeightCache: [CGFloat: CGFloat] = [:]

    private var descriptionLineHeight: CGFloat {
        let size = descriptionFontSize
        if let cached = Self.lineHeightCache[size] { return cached }
        let height = NSLayoutManager().defaultLineHeight(
            for: NSFont.systemFont(ofSize: size, weight: .ultraLight)
        )
        Self.lineHeightCache[size] = height
        return height
    }

    private var descriptionScrollHeight: CGFloat {
        let lineSpacing: CGFloat = 1.5
        let lines = CGFloat(descriptionLineCount)
        return ceil(descriptionLineHeight * lines + lineSpacing * max(0, lines - 1) + 1)
    }

    private var heroPadding: CGFloat {
        switch mode {
        case .wide, .medium: return 20
        case .compact:       return 16
        case .narrow:        return 14
        }
    }

    private var statsTrailingPadding: CGFloat {
        heroPadding + 6
    }

    private var statsBottomPadding: CGFloat {
        heroPadding + actionBottomPadding + 4
    }

    private func traceBodyChanges() {
        guard HomeDebugFlags.logBodyChanges else { return }
        let _ = Self._printChanges()
        Log.debug("[HomeHeroView/body] re-eval", category: .ui)
    }

    var body: some View {
        let _ = traceBodyChanges()
        ZStack(alignment: .topLeading) {
            backdropView
                .allowsHitTesting(false)
            heroContent
                .zIndex(1)
            HomeHeroCoverPreview(
                image: heroBackdrop == nil ? nil : coverImage,
                side: artworkLeadingWidth
            )
            .zIndex(2)
        }
        .frame(height: heroHeight)
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(GlassStyleTokens.highlightGradient, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Color.white.opacity(colorScheme == .dark ? 0.12 : 0.08), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .scaleEffect(isHovering ? 1.005 : 1.0)
        .motionAnimation(.microInteraction, value: isHovering)
        .onHover { hovering in
            isHovering = hovering
        }
        .sheet(item: $trackToEdit) { track in
            TrackEditSheet(track: track)
                .environmentObject(ThemeStore.shared)
        }
        .sheet(isPresented: $isShowingDescriptionReader) {
            DetailDescriptionReaderSheet(
                title: "歌曲详情",
                systemImage: "music.note",
                subtitle: "\(track.title) - \(track.artist)",
                text: heroDescription,
                artworkImage: coverImage,
                artworkData: track.artworkData,
                paletteOverride: heroPalette.appForeground,
                accentColorOverride: colorScheme == .dark ? heroPalette.uiAccentOnDarkColor : heroPalette.uiAccentOnLightColor
            )
            .environmentObject(ThemeStore.shared)
        }
        .trackDeletionConfirmation(item: $trackDeletionRequest) { tracks in
            Task {
                await libraryVM.deleteTracks(tracks)
            }
        }
        .task(id: track.id) {
            await loadCoverImage()
        }
        .task(id: heroBackdropRequestID) {
            await refreshHeroBackdropsForCurrentLayout()
        }
        .onAppear { recomputeHeroPalette() }
        .onChange(of: heroAnalysis) { _, _ in recomputeHeroPalette() }
        .onChange(of: colorScheme) { _, _ in recomputeHeroPalette() }
        .onChange(of: appSettings.accentColor) { _, _ in recomputeHeroPalette() }
        .onChange(of: appSettings.globalArtworkTintEnabled) { _, _ in recomputeHeroPalette() }
        .task(id: readabilityInput) { await updateReadability() }
        .overlay { heroReadabilityDebugOverlay }
    }

    // MARK: - Local rendered-region readability

    private struct ReadabilityInput: Equatable {
        let trackID: UUID
        let image: ObjectIdentifier
        let viewport: CGSize
        let frames: [HomeHeroRegion: CGRect]
        let candidates: ArtworkReadabilityCandidates
    }

    private var readabilityInput: ReadabilityInput? {
        guard let heroBackdrop, heroBackdrop.readabilityMap != nil else { return nil }
        return ReadabilityInput(
            trackID: track.id, image: ObjectIdentifier(heroBackdrop.image), viewport: heroBackdropLayoutSize,
            frames: regionFrames, candidates: heroPalette.readabilityCandidates
        )
    }

    private func updateReadability() async {
        guard !Task.isCancelled else { return }
        guard let input = readabilityInput, let heroBackdrop, let map = heroBackdrop.readabilityMap else {
            regionDecisions = [:]
            return
        }
        let layout = HomeHeroBackdropLayout(viewport: input.viewport, image: heroBackdrop.image)
        let decisions = await layout.decisions(map: map, frames: input.frames, candidates: input.candidates)
        guard !Task.isCancelled, input == readabilityInput else { return }
        // Commit all groups together, without interpolating through grey.
        withTransaction(Transaction(animation: nil)) {
            regionDecisions = decisions
        }
    }

    @ViewBuilder
    private var heroReadabilityDebugOverlay: some View {
        #if DEBUG
        if ProcessInfo.processInfo.environment["READABILITY_REGION_DEBUG"] == "1" {
            GeometryReader { _ in
                ZStack(alignment: .topLeading) {
                    ForEach(HomeHeroRegion.allCases, id: \.self) { region in
                        if let rect = regionFrames[region] {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Color.green.opacity(0.15))
                                .frame(width: rect.width, height: rect.height)
                                .position(x: rect.midX, y: rect.midY)
                        }
                    }
                    VStack(alignment: .leading) {
                        ForEach(HomeHeroRegion.allCases, id: \.self) { region in
                            let decision = regionDecisions[region]
                            let dark = decision?.darkForegroundRobustContrast ?? 0
                            let light = decision?.lightForegroundRobustContrast ?? 0
                            Text("\(region.rawValue) \(decision?.polarity.rawValue ?? "pending") dark=\(String(format: "%.2f", dark)) light=\(String(format: "%.2f", light)) \(decision?.reason.rawValue ?? "-")")
                        }
                        Text("cs=\(String(heroArtworkChecksum & 0xFFFF, radix: 16))")
                    }
                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                    .foregroundStyle(.green)
                    .padding(4)
                    .background(Color.black.opacity(0.55))
                    .cornerRadius(4)
                    .padding(6)
                }
            }
            .allowsHitTesting(false)
        }
        #endif
    }

    private var heroBlurConfig: CoverGradientBlurConfig {
        CoverGradientBlurConfig(
            blurRadius: 240,
            colorOverlayOpacity: 0.46,
            transitionDuration: 0.35,
            edgeStripWidth: 3.0,
            blurStartRatio: 0.08,
            blurEndRatio: 0.9,
            overlayOffsetRatio: 0.0,
            blurCurveGamma: 5.0,
            overlayCurveGamma: 3.0,
            overlayStartRatioFromEdge: 0.28,
            edgeFillMode: .pixelStretch,
            blurMaskMode: .progressiveRamp,
            // Keep the cover mostly crisp, then start the progressive ramp a
            // little inside its right edge and continue it through the
            // pixel-stretched extension.
            blurStartRatioFromEdge: 0.30,
            blurAlphaCoefficients: (0, 0, 1.8, -0.8),
            extensionFloorStrength: 0.2,
            progressiveProfile: Self.heroProgressiveProfile
        )
    }

    /// Height of the rendered backdrop; the card scales it to fit.
    private static let backdropRenderHeight: CGFloat = 380

    /// The fullscreen leading curve, shrunk from a typical fullscreen cover
    /// (about 900 pt tall) to the Hero's rendered cover, so both blur alike.
    private static let heroProgressiveProfile = CoverProgressiveBlurProfile.leading
        .scaled(by: Double(backdropRenderHeight / 900))

    /// The Hero always reserves a square, full-height artwork column. This is
    /// intentionally independent of image load state and source pixel aspect
    /// ratio so text/buttons never slide left onto the cover while loading or
    /// during a wide-window resize.
    private var artworkLeadingWidth: CGFloat {
        heroHeight
    }

    /// Width of the card as laid out by SwiftUI. `containerWidth` is a
    /// quantized parent-layout hint; using the measured width here prevents a
    /// small mismatch from making the display-side aspect-fill crop the
    /// artwork vertically at particular window widths.
    private var heroLayoutWidth: CGFloat {
        heroBackdropLayoutSize.width > 1 ? heroBackdropLayoutSize.width : containerWidth
    }

    /// Dynamic backdrop render target size matching the actual card aspect
    /// ratio so the cover area is not cropped by a mismatched fixed size.
    private var heroBackdropTargetSize: CGSize {
        let renderSize = heroBackdropRenderSize
        let aspect = renderSize.width > 1 && renderSize.height > 1
            ? renderSize.width / renderSize.height
            : heroLayoutWidth / max(1, heroHeight)
        let targetHeight = Self.backdropRenderHeight
        let targetWidth = round(targetHeight * aspect)
        return CGSize(width: max(1, targetWidth), height: targetHeight)
    }

    private func updateHeroBackdropLayoutSize(_ size: CGSize) {
        guard size.width > 1, size.height > 1 else { return }
        guard abs(size.width - heroBackdropLayoutSize.width) > 0.5
                || abs(size.height - heroBackdropLayoutSize.height) > 0.5 else {
            return
        }
        heroBackdropLayoutSize = size
        commitHeroBackdropRenderSize()
    }

    private func commitHeroBackdropRenderSize() {
        let size = heroBackdropLayoutSize
        guard size.width > 1, size.height > 1 else { return }
        guard abs(size.width - heroBackdropRenderSize.width) > 0.5
                || abs(size.height - heroBackdropRenderSize.height) > 0.5 else {
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - lastHeroBackdropSizeCommit
        if heroBackdropRenderSize == .zero
            || (elapsed >= Self.heroBackdropResizeInterval && !isHeroBackdropRendering) {
            lastHeroBackdropSizeCommit = now
            heroBackdropRenderSize = size
            return
        }
        guard !isHeroBackdropSizeCommitScheduled else { return }
        isHeroBackdropSizeCommitScheduled = true
        let delay = max(Self.heroBackdropResizeInterval - elapsed, 1.0 / 60.0)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            isHeroBackdropSizeCommitScheduled = false
            commitHeroBackdropRenderSize()
        }
    }

    /// Changes when the artwork, its decoded cover or the rendered card aspect
    /// ratio changes. The checksum is known before the cover decodes, so cover
    /// readiness is part of the identity; otherwise the render that found no
    /// cover would never run again. The matching task debounces live resize and
    /// replaces the existing composite only after a correctly sized render is ready.
    private var heroBackdropRequestID: String {
        let targetSize = heroBackdropTargetSize
        let coverState = coverImage == nil ? "pending" : "ready"
        return "\(track.id)-\(heroArtworkChecksum)-\(coverState)-\(Int(targetSize.width))x\(Int(targetSize.height))"
    }

    @ViewBuilder
    private var backdropView: some View {
        GeometryReader { geometry in
            Group {
                if let heroBackdrop {
                    heroBackdropLayer(heroBackdrop.image, geometry: geometry)
                } else {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(
                            ColorRenderingAdapter.makeSwiftUIColor(artworkDominantColor)
                                .opacity(colorScheme == .dark ? 0.42 : 0.26)
                        )
                        .overlay(
                            LinearGradient(
                                colors: [
                                    Color.black.opacity(colorScheme == .dark ? 0.34 : 0.08),
                                    Color.black.opacity(colorScheme == .dark ? 0.16 : 0.02),
                                ],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                }
            }
            .onAppear {
                updateHeroBackdropLayoutSize(geometry.size)
            }
            .onChange(of: geometry.size) { _, newSize in
                updateHeroBackdropLayoutSize(newSize)
            }
        }
    }

    private func heroBackdropLayer(_ image: CGImage, geometry: GeometryProxy) -> some View {
        // The composite keeps its own aspect ratio at the card's height, so
        // the cover stays square and aligned with `artworkLeadingWidth` while
        // the next size renders. Beneath it the same composite fills the card;
        // only its blurred right side shows, where stretching reads as nothing.
        let height = max(1, geometry.size.height)
        let fittedWidth = HomeHeroBackdropLayout(viewport: geometry.size, image: image).fittedWidth
        return ZStack(alignment: .leading) {
            Image(decorative: image, scale: 1, orientation: .up)
                .resizable()
                .interpolation(.medium)
                .frame(width: geometry.size.width, height: geometry.size.height)
            Image(decorative: image, scale: 1, orientation: .up)
                .resizable()
                .interpolation(.medium)
                .frame(width: fittedWidth, height: height)
        }
        .frame(width: geometry.size.width, height: geometry.size.height, alignment: .leading)
        .clipped()
    }

    private var heroContent: some View {
        ZStack(alignment: .topLeading) {
            trackInfoView
                .heroRegion(.info, frames: $regionFrames)
                .padding(.top, heroTopPadding)
                .padding(.leading, heroPadding + artworkLeadingWidth)
                .padding(.trailing, heroPadding)
                .padding(.bottom, heroPadding)
                .contentShape(Rectangle())
                .onTapGesture {
                    playHeroTrack()
                }
                .zIndex(1)

            statsLine
                .heroRegion(.stats, frames: $regionFrames)
                .padding(.trailing, statsTrailingPadding)
                .padding(.bottom, statsBottomPadding)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .allowsHitTesting(false)
                .zIndex(2)

            actionButtons
                .padding(.leading, heroPadding + artworkLeadingWidth)
                .padding(.bottom, heroPadding + actionBottomPadding)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                .allowsHitTesting(true)
                .zIndex(3)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .layoutPriority(1)
        .coordinateSpace(name: HomeHeroRegion.space)
    }

    @ViewBuilder
    private var trackInfoView: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(track.title)
                .font(.system(size: titleFontSize, weight: .semibold))
                .tracking(0)
                .lineLimit(2)
                .foregroundStyle(textProfile(for: .info).primaryColor)
                .blendMode(textProfile(for: .info).blendMode)

            artistAlbumLine
            descriptionLine
        }
    }

    private var actionBottomPadding: CGFloat {
        switch mode {
        case .wide, .medium: return 8
        case .compact:       return 6
        case .narrow:        return 4
        }
    }

    private var actionButtons: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                playButton
                moreButton
                switchTrackButton
            }
            .heroRegion(.actions, frames: $regionFrames)
        }
        .environment(\.colorScheme, polarity(for: .actions).usesDarkForeground ? .light : .dark)
    }

    @ViewBuilder
    private var artistAlbumLine: some View {
        HStack(spacing: 0) {
            Text(track.artist)
                .foregroundStyle(textProfile(for: .info).secondaryColor)
                .blendMode(textProfile(for: .info).blendMode)
            let albumTitle = LibraryNormalization.displayAlbum(track.album)
            if !LibraryNormalization.isUnknownAlbum(track.album), !albumTitle.isEmpty {
                Text(" - ")
                    .foregroundStyle(textProfile(for: .info).tertiaryColor)
                    .blendMode(textProfile(for: .info).blendMode)
                Text(albumTitle)
                    .foregroundStyle(textProfile(for: .info).secondaryColor)
                    .blendMode(textProfile(for: .info).blendMode)
            }
        }
        .font(.system(size: mode == .narrow ? 12 : 14, weight: .medium))
        .lineLimit(1)
    }

    @ViewBuilder
    private var descriptionLine: some View {
        let description = heroDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if !description.isEmpty {
            AppKitFullTextScrollView(
                text: description,
                font: NSFont.systemFont(ofSize: descriptionFontSize, weight: .ultraLight),
                textColor: NSColor(textProfile(for: .info).secondaryColor),
                lineSpacing: 1.5,
                showsVerticalScroller: false,
                onClick: { isShowingDescriptionReader = true }
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: descriptionScrollHeight, alignment: .top)
            .blendMode(textProfile(for: .info).blendMode)
            .clipped()
            .layoutPriority(1)
            .padding(.top, 4)
        }
    }

    private var heroDescription: String {
        let trackDescription = track.userDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trackDescription.isEmpty { return trackDescription }
        return libraryVM.albumEntries
            .first { $0.canonicalKey == track.albumGroupKey }?
            .description
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    @ViewBuilder
    private var statsLine: some View {
        HStack(spacing: 8) {
            Text(formattedDuration)
            let stats = libraryVM.preferenceStats(for: track.id)
            if stats.playCount > 0 {
                Text("\(stats.playCount) 次播放")
            }
        }
        .font(.caption)
        .foregroundStyle(textProfile(for: .stats).tertiaryColor)
        .blendMode(textProfile(for: .stats).blendMode)
    }

    private var playButton: some View {
        Button {
            playHeroTrack()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "play.fill")
                    .font(.system(size: heroButtonIconSize, weight: .semibold))
                    .foregroundStyle(heroButtonForeground)
                Text("播放")
                    .font(.system(size: heroButtonTextSize, weight: .medium))
                    .foregroundStyle(textProfile(for: .actions).primaryColor)
                    .blendMode(textProfile(for: .actions).blendMode)
            }
            .padding(.horizontal, heroButtonHorizontalPadding)
            .frame(height: heroButtonHeight)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .modifier(HomeHeroHeaderGlassModifier(shape: Capsule()))
        .transaction { transaction in
            transaction.animation = nil
        }
    }

    private var moreButton: some View {
        Menu {
            TrackActionMenuContent(
                track: track,
                selectedPlaylistID: nil,
                onPlay: {
                    playHeroTrack()
                },
                onPlayNext: playbackCoordinator.canInsertTracksAfterCurrent
                    ? { playbackCoordinator.insertTracksAfterCurrent([track]) }
                    : nil,
                onEditTrack: { trackToEdit = $0 },
                onDeleteFromLibraryRequest: { track in
                    trackDeletionRequest = TrackDeletionConfirmationRequest(tracks: [track])
                }
            )
        } label: {
            ZStack {
                Circle()
                    .fill(Color.clear)

                HStack(spacing: max(2.5, heroButtonIconSize * 0.22)) {
                    ForEach(0..<3, id: \.self) { _ in
                        Circle()
                            .fill(heroButtonForeground)
                            .frame(
                                width: max(3.2, heroButtonIconSize * 0.34),
                                height: max(3.2, heroButtonIconSize * 0.34)
                            )
                    }
                }
                .frame(width: heroButtonHeight, height: heroButtonHeight, alignment: .center)
                .transaction { transaction in
                    transaction.animation = nil
                }
            }
            .frame(width: heroButtonHeight, height: heroButtonHeight, alignment: .center)
            .contentShape(Circle())
            .modifier(HomeHeroHeaderGlassModifier(shape: Circle()))
        }
        .labelStyle(.titleAndIcon)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .frame(width: heroButtonHeight, height: heroButtonHeight)
        .fixedSize()
        .tint(heroButtonForeground)
        .transaction { transaction in
            transaction.animation = nil
        }
    }

    @ViewBuilder
    private var switchTrackButton: some View {
        if let onSwitchTrack {
            Button {
                onSwitchTrack()
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: heroButtonIconSize, weight: .semibold))
                    .foregroundStyle(heroButtonForeground)
                    .frame(width: heroButtonHeight, height: heroButtonHeight, alignment: .center)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .modifier(HomeHeroHeaderGlassModifier(shape: Circle()))
            .help("切换顶部横幅歌曲")
            .transaction { transaction in
                transaction.animation = nil
            }
        }
    }

    private var formattedDuration: String {
        let minutes = Int(track.duration) / 60
        let seconds = Int(track.duration) % 60
        return String(format: "%d:%02d", minutes, seconds)
    }

    private func playHeroTrack() {
        playbackCoordinator.playTrack(
            track,
            inQueueFrom: libraryVM.allTracks,
            libraryQueueSource: .librarySelection("home")
        )
    }

    private func loadCoverImage() async {
        let artworkCacheKey = HomeArtworkMemoryStore.heroCoverKey(for: track)
        coverImage = HomeArtworkMemoryStore.shared.cachedImage(for: artworkCacheKey)
        heroBackdrop = nil
        heroArtworkChecksum = 0
        heroAnalysis = nil
        regionDecisions = [:]

        // Home uses a LazyVStack, so scrolling away and back can rematerialize
        // this card without changing the track. Keep the raw artwork metadata together;
        // otherwise every rematerialization repeats checksuming, image decoding
        // and detached colour analysis before the already-cached backdrop can be reused.
        if let cached = HomeHeroArtworkCache.shared.snapshot(for: artworkCacheKey) {
            heroArtworkChecksum = cached.checksum
            coverImage = cached.image ?? coverImage
            heroAnalysis = cached.analysis
            return
        }

        let artworkURL = track.existingArtworkURL()
        let checksum: UInt64
        let key: String

        if let artworkURL {
            checksum = ColorMath.fnv1a(artworkURL.standardizedFileURL.path)
            heroArtworkChecksum = checksum
            key = ArtworkLoader.fileCacheKey(
                fileURL: artworkURL,
                targetPixelSize: CGSize(width: 480, height: 480)
            )
            async let imageTask = ArtworkLoader.loadImage(
                fileURL: artworkURL,
                cacheKey: key,
                targetPixelSize: CGSize(width: 480, height: 480),
                derivativeStore: cacheServices.artworkDerivativeStore
            )
            async let analysisTask: ArtworkColorAnalysis? = Task.detached(priority: .userInitiated) {
                ArtworkColorExtractor.analyze(from: artworkURL)
            }.value

            let image = await imageTask
            guard heroArtworkChecksum == checksum else { return }
            presentLoadedCover(image, for: artworkCacheKey)
            let analysis = await analysisTask
            guard heroArtworkChecksum == checksum else { return }
            heroAnalysis = analysis
            cacheLoadedArtwork(checksum: checksum, analysis: analysis, for: artworkCacheKey)
        } else {
            let data = await track.loadArtworkDataOffMainIfNeeded()
            guard let data, !data.isEmpty else { return }
            checksum = ArtworkLoader.checksum(for: data)
            heroArtworkChecksum = checksum
            key = ArtworkLoader.cacheKey(
                trackID: track.id,
                checksum: checksum,
                targetPixelSize: CGSize(width: 480, height: 480)
            )
            async let imageTask = ArtworkLoader.loadImage(
                artworkData: data,
                cacheKey: key,
                targetPixelSize: CGSize(width: 480, height: 480),
                derivativeStore: cacheServices.artworkDerivativeStore
            )
            // Analyze locally so the hero's text/dominant colours track this card's
            // artwork, not the currently-playing track's ThemeStore palette.
            async let analysisTask: ArtworkColorAnalysis? = Task.detached(priority: .userInitiated) {
                ArtworkColorExtractor.analyze(from: data)
            }.value
            let image = await imageTask
            // Guard against a stale completion from a previous track — only apply
            // the result if this hero card's artwork hasn't changed underneath us.
            guard heroArtworkChecksum == checksum else { return }
            presentLoadedCover(image, for: artworkCacheKey)
            let analysis = await analysisTask
            guard heroArtworkChecksum == checksum else { return }
            heroAnalysis = analysis
            cacheLoadedArtwork(checksum: checksum, analysis: analysis, for: artworkCacheKey)
        }
    }

    /// The backdrop render needs only the cover, so it is presented as soon as
    /// it decodes instead of waiting for colour analysis.
    private func presentLoadedCover(_ image: NSImage?, for artworkCacheKey: String) {
        guard let image else { return }
        coverImage = image
        HomeArtworkMemoryStore.shared.store(image, for: artworkCacheKey)
    }

    /// A cached snapshot ends later visits before the cover is loaded again, so
    /// a failed load is not cached.
    private func cacheLoadedArtwork(
        checksum: UInt64,
        analysis: ArtworkColorAnalysis?,
        for artworkCacheKey: String
    ) {
        guard let coverImage else { return }
        HomeHeroArtworkCache.shared.store(
            checksum: checksum,
            image: coverImage,
            analysis: analysis,
            for: artworkCacheKey
        )
    }

    /// Regenerate the single composited cover + progressive-blur backdrop for
    /// the current card aspect ratio. `commitHeroBackdropRenderSize` paces
    /// resize requests so renders never pile up; the old composite stays
    /// visible until the new one is ready, so there is no empty flash.
    private func refreshHeroBackdropsForCurrentLayout() async {
        guard
            heroArtworkChecksum != 0,
            let coverImage
        else { return }

        let initialChecksum = heroArtworkChecksum
        let initialRequestID = heroBackdropRequestID
        let initialTargetSize = heroBackdropTargetSize
        if let cached = HomeHeroBackdropCache.shared.artifact(
            checksum: initialChecksum,
            targetSize: initialTargetSize
        ) {
            guard
                !Task.isCancelled,
                heroArtworkChecksum == initialChecksum,
                heroBackdropRequestID == initialRequestID
            else { return }
            heroBackdrop = cached
            return
        }

        guard !Task.isCancelled else { return }

        let checksum = heroArtworkChecksum
        let requestID = heroBackdropRequestID
        let targetSize = heroBackdropTargetSize
        isHeroBackdropRendering = true
        defer { isHeroBackdropRendering = false }
        let backdrop = await renderHeroBackdrop(
            coverImage: coverImage,
            checksum: checksum,
            targetSize: targetSize
        )
        guard
            !Task.isCancelled,
            heroArtworkChecksum == checksum,
            heroBackdropRequestID == requestID,
            let backdrop
        else { return }

        heroBackdrop = backdrop
    }

    private func renderHeroBackdrop(
        coverImage: NSImage,
        checksum: UInt64,
        targetSize: CGSize
    ) async -> HomeHeroBackdropArtifact? {
        let config = heroBlurConfig
        let cacheKey = homeHeroBackdropCacheKey(
            checksum: checksum,
            targetSize: targetSize
        )

        if let cached = HomeHeroBackdropCache.shared.artifact(for: cacheKey) {
            return cached
        }

        let rendered = await Task.detached(priority: .utility) { () -> HomeHeroBackdropArtifact? in
            autoreleasepool {
                guard
                    let prepared = CoverGradientBlurRenderer.preparedArtworkImage(
                        artworkData: nil,
                        artworkImage: coverImage,
                        targetSize: targetSize
                    )
                else { return nil }

                guard let image = CoverGradientBlurRenderer.render(
                    artworkCGImage: prepared,
                    targetSize: targetSize,
                    dominantColor: nil,
                    config: config,
                    displayScale: 1.0
                ) else { return nil }

                // Build the readability map from the final rendered image in
                // the same detached task - never on the main thread. A failed
                // map build (very rare) still yields the image; the local
                // polarity pass then falls back to light ink.
                let map = RenderedBackdropReadabilityMap.make(from: image)
                return HomeHeroBackdropArtifact(image: image, readabilityMap: map)
            }
        }.value

        if let rendered {
            HomeHeroBackdropCache.shared.setArtifact(rendered, for: cacheKey)
        }
        return rendered
    }
}

/// Keep cover hover updates local and reuse the already-loaded artwork.
/// The clear image exists only during hover and its opacity transition.
private struct HomeHeroCoverPreview: View {
    let image: NSImage?
    let side: CGFloat

    @State private var isHovering = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            if isHovering, let image {
                // Match the backdrop renderer's center-square crop.
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .frame(width: side, height: side)
                    .clipped()
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: side, height: side)
        .contentShape(Rectangle())
        .motionAnimation(.contentReplacement, value: isHovering)
        .onHover { hovering in
            guard isHovering != hovering else { return }
            isHovering = hovering
        }
        .onDisappear { isHovering = false }
        .accessibilityHidden(true)
    }
}

/// Rendered hero backdrop plus its precomputed readability map. Both are
/// produced in one detached task and cached together so the local polarity
/// pass has the map available the moment the image is displayed. `readabilityMap`
/// is optional only because `CGImage` -> luminance-map conversion could fail
/// on a degenerate image; the visual is still usable in that case.
private struct HomeHeroBackdropArtifact: Sendable {
    let image: CGImage
    let readabilityMap: RenderedBackdropReadabilityMap?
}

private func homeHeroBackdropCacheKey(
    checksum: UInt64,
    targetSize: CGSize
) -> NSString {
    // Bumped to v10: the Hero now uses the GPU progressive blur on a
    // center-square cover; older Core Image composites must never be reused.
    "\(checksum)-\(Int(targetSize.width))x\(Int(targetSize.height))-home-hero-v10" as NSString
}

private struct HomeHeroArtworkSnapshot {
    let checksum: UInt64
    let image: NSImage?
    let analysis: ArtworkColorAnalysis?
}

@MainActor
private final class HomeHeroArtworkCache {
    static let shared = HomeHeroArtworkCache()

    private final class SnapshotBox: NSObject {
        let snapshot: HomeHeroArtworkSnapshot

        init(_ snapshot: HomeHeroArtworkSnapshot) {
            self.snapshot = snapshot
        }
    }

    private let cache = NSCache<NSString, SnapshotBox>()

    private init() {
        cache.countLimit = 1
        cache.totalCostLimit = 4 * 1024 * 1024
    }

    func snapshot(for key: String) -> HomeHeroArtworkSnapshot? {
        cache.object(forKey: key as NSString)?.snapshot
    }

    func store(
        checksum: UInt64,
        image: NSImage?,
        analysis: ArtworkColorAnalysis?,
        for key: String
    ) {
        let snapshot = HomeHeroArtworkSnapshot(
            checksum: checksum,
            image: image,
            analysis: analysis
        )
        let imageCost: Int
        if let image, let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            imageCost = max(1, cgImage.bytesPerRow * cgImage.height)
        } else {
            imageCost = 0
        }
        cache.setObject(
            SnapshotBox(snapshot),
            forKey: key as NSString,
            cost: imageCost
        )
    }

    func clearMemory() {
        cache.removeAllObjects()
    }
}

private final class HomeHeroBackdropCache {
    static let shared = HomeHeroBackdropCache()

    private final class ImageBox: NSObject {
        let image: CGImage
        let readabilityMap: RenderedBackdropReadabilityMap?

        init(_ image: CGImage, _ readabilityMap: RenderedBackdropReadabilityMap?) {
            self.image = image
            self.readabilityMap = readabilityMap
        }
    }

    private let cache = NSCache<NSString, ImageBox>()

    private init() {
        cache.countLimit = 1
        cache.totalCostLimit = 4 * 1024 * 1024
    }

    func artifact(for key: NSString) -> HomeHeroBackdropArtifact? {
        guard let box = cache.object(forKey: key) else { return nil }
        return HomeHeroBackdropArtifact(image: box.image, readabilityMap: box.readabilityMap)
    }

    func artifact(checksum: UInt64, targetSize: CGSize) -> HomeHeroBackdropArtifact? {
        artifact(for: homeHeroBackdropCacheKey(checksum: checksum, targetSize: targetSize))
    }

    func setArtifact(_ artifact: HomeHeroBackdropArtifact, for key: NSString) {
        let cost = max(1, artifact.image.bytesPerRow * artifact.image.height)
        cache.setObject(ImageBox(artifact.image, artifact.readabilityMap), forKey: key, cost: cost)
    }

    func clearMemory() {
        cache.removeAllObjects()
    }
}

@MainActor
func clearHomeHeroArtworkMemoryCaches() {
    HomeHeroArtworkCache.shared.clearMemory()
    HomeHeroBackdropCache.shared.clearMemory()
}

nonisolated enum HomeHeroRegion: String, CaseIterable, Hashable, Sendable {
    case info, actions, stats

    static let space = "HomeHeroContent"
}

/// The top image fits the card height and is leading-aligned. During a live
/// resize, a wider card exposes the stretched copy beneath its trailing edge.
struct HomeHeroBackdropLayout {
    let viewport: CGSize
    let fittedWidth: CGFloat

    init(viewport: CGSize, image: CGImage) {
        self.viewport = viewport
        fittedWidth = max(1, viewport.height) * CGFloat(image.width) / CGFloat(max(1, image.height))
    }

    func regions(behind frame: CGRect) -> [NormalizedReadabilityRegion] {
        let visible = frame.intersection(CGRect(origin: .zero, size: viewport))
        guard !visible.isEmpty else { return [] }
        let fitted = CGSize(width: fittedWidth, height: viewport.height)
        let top = visible.intersection(CGRect(origin: .zero, size: fitted))
        var regions: [NormalizedReadabilityRegion] = []
        if !top.isEmpty { regions.append(.from(rect: top, canvasSize: fitted)) }
        if visible.maxX > fittedWidth {
            let x = max(visible.minX, fittedWidth)
            let tail = CGRect(x: x, y: visible.minY, width: visible.maxX - x, height: visible.height)
            regions.append(.from(rect: tail, canvasSize: viewport))
        }
        return regions
    }

    func decisions(
        map: RenderedBackdropReadabilityMap, frames: [HomeHeroRegion: CGRect],
        candidates: ArtworkReadabilityCandidates
    ) async -> [HomeHeroRegion: LocalForegroundDecision] {
        var result: [HomeHeroRegion: LocalForegroundDecision] = [:]
        for (region, frame) in frames {
            guard !Task.isCancelled else { return [:] }
            let query = BackdropReadabilityQuery(samples: [(map, regions(behind: frame))])
            switch region {
            case .actions:
                // The label and the glass follow the same decision as the icons.
                result[region] = await query.decision(
                    dark: candidates.darkOnLightBackground.iconForeground,
                    light: candidates.lightOnDarkBackground.iconForeground
                )
            case .info, .stats:
                result[region] = await query.plusBlendDecision()
            }
        }
        return result
    }
}

private extension View {
    func heroRegion(_ region: HomeHeroRegion, frames: Binding<[HomeHeroRegion: CGRect]>) -> some View {
        onGeometryChange(for: CGRect.self) { proxy in
            let frame = proxy.frame(in: .named(HomeHeroRegion.space))
            let expansion = ColorSystemTokens.ReadabilityForeground.regionExpansionPoints
            return frame.isEmpty ? .zero : frame.insetBy(dx: -expansion, dy: -expansion).integral
        } action: { frame in
            frames.wrappedValue[region] = frame
        }
    }
}

private struct HomeHeroHeaderGlassModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .background(shape.fill(Color.black.opacity(colorScheme == .dark ? 0.16 : 0.06)))
            .glassEffect(.clear, in: shape)
            .overlay {
                shape
                    .strokeBorder(GlassStyleTokens.highlightGradient, lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .overlay {
                shape
                    .strokeBorder(Color.white.opacity(0.15), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
            .clipShape(shape)
    }
}
