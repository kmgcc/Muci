//
//  HomeView.swift
//  myPlayer2
//
//  Home page root container.
//
//  `HomePage` lays out the sections; `StoreHomeView` supplies its content
//  and actions. Mounted by `HomeFullWindowRoot`
//  inside the AppKit window's full-window Home host (a sibling layer
//  between the art background and the split view). Reads
//  `HomeWindowLayoutState.shared` to decide which sections align inside
//  the center column (Hero / Playlists / Insights / footer) and which
//  extend to full window width (album / artist carousels).
//

import AppKit
import MotionKit
import MuciColor
import MuciTheme
import PopupKit
import SwiftUI

/// The Home page: the sections in the user's order over the ambient
/// backdrop. Content and actions come from the library's root view.
struct HomePage: View {
    let content: HomeContent
    /// The first content is still being built.
    let isPreparing: Bool
    /// The library is empty and another player's song is shown.
    var isExternalEmptyState = false
    /// Warms the covers the layout shows first.
    var warmArtwork: ((HomeLayoutMode, [HomeSection]) -> Void)?

    @Environment(\.homeActions) private var actions
    @Environment(AppSettings.self) private var settings
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.motionPolicy) private var configuredMotionPolicy
    @Environment(\.motionTokens) private var motionTokens
    @State private var layout = HomeWindowLayoutState.shared
    /// Stored as a plain `let` to a singleton — NEVER `@StateObject` or
    /// `@ObservedObject`. The motion state's `scrollOffsetY` publishes on
    /// every scroll frame, so observing it from this view's body would make
    /// every scroll tick invalidate Hero / Playlists / Artists / Albums /
    /// Insights and tank scroll smoothness. Only the AppKit ambient layer
    /// reacts to scroll motion; SwiftUI bodies stay decoupled.
    private let ambientMotion = HomeAmbientMotionState.shared

    private var motionPolicy: MotionPolicy {
        configuredMotionPolicy.resolving(accessibilityReduceMotion: reduceMotion)
    }

    var body: some View {
        HomeThemeSnapshotReader { homeTheme in
            PagePresentation(
                revision: contentTransitionKey,
                colorScheme: colorScheme,
                accentColor: homeTheme.accentColor,
                isPresented: (layout.allowsHomeInteraction || (layout.isHomeMode && layout.isEmbeddedFullscreenActive && !layout.isHomeSearchActive)) && !isPreparing
            ) {
                if isPreparing {
                    startupLoadingView
                } else if content.stats.totalTrackCount == 0 {
                    if isExternalEmptyState {
                        externalBrandEmptyView(theme: homeTheme)
                    } else {
                        emptyLibraryView(theme: homeTheme)
                    }
                } else {
                    scrollContent(theme: homeTheme)
                }
            } placeholder: {
                if isPreparing { startupLoadingView }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var contentTransitionKey: String {
        if isPreparing { return "loading" }
        if content.stats.totalTrackCount == 0 {
            return isExternalEmptyState ? "empty-brand" : "empty-local"
        }
        return "content"
    }

    private func centerPaneContainer<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        let snap = layout.discreteSnapshot
        let leftInset = snap.hasValidLayout ? CGFloat(snap.leftInset) : 0
        let rightInset = snap.hasValidLayout ? CGFloat(snap.rightInset) : 0

        return HStack(spacing: 0) {
            Color.clear
                .frame(width: leftInset)

            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.top, 56)
                .padding(.bottom, startupLoadingBottomInset)

            Color.clear
                .frame(width: rightInset)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var startupLoadingView: some View {
        centerPaneContainer {
            ProgressView()
        }
        .transition(.opacity.animation(motionPolicy.animation(for: motionTokens[.contentReplacement])))
    }

    private var startupLoadingBottomInset: CGFloat {
        let miniPlayerHeight = layout.miniPlayerFrameInWindow.height
        return miniPlayerHeight > 1 ? miniPlayerHeight + 36 : 120
    }

    private func scrollContent(theme: HomeThemeSnapshot) -> some View {
        // Read only the discrete layout snapshot. This intentionally avoids
        // touching `layout.geometry` so sub-pixel resize / divider-drag ticks
        // do NOT invalidate this body. The continuous geometry pipe is read
        // directly from AppKit by `HomeAmbientRootView` via a Combine
        // publisher on `HomeWindowLayoutState`.
        let snap = layout.discreteSnapshot
        let mode = HomeLayoutMode.from(snap.mode)
        let hPad = mode.horizontalPadding
        let leftInset = CGFloat(snap.leftInset)
        let rightInset = CGFloat(snap.rightInset)
        let centerLeftPad = leftInset + hPad
        let centerRightPad = rightInset + hPad
        // Layout mode follows the center column width so card sizes match
        // the visible center area, not the full window width. Mode is
        // computed from the raw geometry inside `HomeWindowLayoutState` so
        // tier thresholds (560/720/980) are evaluated against pixel-precise
        // input rather than the 16pt-bucketed centerW used for layout.
        let centerW = CGFloat(snap.contentWidthBucket) * 16
        let contentWidth = max(200, centerW - hPad * 2)

        return ZStack(alignment: .topLeading) {
            if snap.hasValidLayout {
                if !HomeDebugFlags.disableAmbient {
                    HomeAmbientShapesBackground(
                        sourceColor: theme.semanticPalette.ambientSurface,
                        sourceAnalysis: theme.semanticPalette.analysis,
                        colorScheme: colorScheme,
                        motionEnabled: motionPolicy == .full
                    )
                }

                homeScrollView(
                    theme: theme,
                    mode: mode,
                    contentWidth: contentWidth,
                    centerLeftPad: centerLeftPad,
                    centerRightPad: centerRightPad,
                    // The inset is rounded to 8pt; half a step keeps the
                    // scroller from slipping under the pane.
                    scrollerTrailingInset: rightInset > 0 ? rightInset + 4 : 0
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func homeScrollView(
        theme: HomeThemeSnapshot,
        mode: HomeLayoutMode,
        contentWidth: CGFloat,
        centerLeftPad: CGFloat,
        centerRightPad: CGFloat,
        scrollerTrailingInset: CGFloat
    ) -> some View {
        // Pre-resolve theme values once at this level so child sections
        // receive them as plain `let` parameters and don't need their own
        // `@EnvironmentObject ThemeStore` subscriptions. The theme snapshot
        // is intentionally supplied by the small reader wrapper above, so
        // Home does not observe every coarse ThemeStore publication.
        let accentColor = theme.accentColor
        let appFgPrimary   = theme.foregroundPalette.primaryColor
        let appFgSecondary = theme.foregroundPalette.secondaryColor
        let appFgTertiary  = theme.foregroundPalette.tertiaryColor

        return ScrollView(.vertical, showsIndicators: true) {
            // `VStack` keeps the 5 dashboard sections instantiated and laid out once.
            // Eliminates view deallocation during downward scrolling and heavy main-thread
            // rematerialization/re-loading when scrolling back up.
            // `GlassEffectContainer` shares backdrop sampling across adjacent glass cards.
            GlassEffectContainer(spacing: 0) {
                VStack(spacing: mode.sectionSpacing) {
                    ForEach(settings.homeSectionOrder) { section in
                        homeSection(
                            section,
                            mode: mode,
                            contentWidth: contentWidth,
                            centerLeftPad: centerLeftPad,
                            centerRightPad: centerRightPad,
                            accentColor: accentColor,
                            titleColor: appFgPrimary,
                            subtitleColor: appFgSecondary,
                            tertiaryColor: appFgTertiary
                        )
                    }

                    footer(theme: theme)
                        .padding(.leading, centerLeftPad)
                        .padding(.trailing, centerRightPad)

                    // Bottom safe space so the Mini Player doesn't cover footer text.
                    Color.clear.frame(height: 120)
                }
            }
            // Top safe-area inset so the Hero card clears the unified
            // titlebar/toolbar at the initial scroll position. The
            // window uses `.fullSizeContentView`, so the toolbar
            // occupies the top ~52pt of the content area; 56pt gives
            // the Hero a comfortable cushion below it.
            .padding(.top, 56)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, alignment: .top)
            // The side paddings already include the scroller's column.
            .scrollbarContentInset(0)
        }
        // Home spans the whole window, under the sidebar and lyrics panes. Keep
        // the scroller at the center column's edge and below the toolbar, where
        // it is visible and receives the pointer.
        .contentMargins(.trailing, scrollerTrailingInset, for: .scrollIndicators)
        .contentMargins(.top, 56, for: .scrollIndicators)
        // SwiftUI-native scroll offset observation. Replaces the previous
        // AppKit `enclosingScrollView` probe, which on Home was hosted via
        // `.background(...)` outside the inner NSScrollView and therefore
        // never resolved. The action runs on the main actor and is the
        // single feed point for `HomeAmbientMotionState.shared`, which the
        // AppKit ambient layer subscribes to via Combine.
        .onScrollGeometryChange(for: CGFloat.self) { geo in
            geo.contentOffset.y
        } action: { _, newValue in
            ambientMotion.setScrollOffset(newValue)
        }
        .scrollbarViewport()
        .task(id: homeArtworkPreheatToken(mode: mode, sectionOrder: settings.homeSectionOrder)) {
            warmArtwork?(mode, settings.homeSectionOrder)
        }
        .transaction { transaction in
            transaction.animation = nil
        }
    }

    private func homeArtworkPreheatToken(
        mode: HomeLayoutMode,
        sectionOrder: [HomeSection]
    ) -> String {
        [
            "mode:\(mode)",
            "tracks:\(content.stats.totalTrackCount)",
            "hero:\(content.hero?.id.uuidString ?? "none")",
            "albums:\(content.albums.prefix(10).map(\.id).joined(separator: ","))",
            "artists:\(content.artists.prefix(10).map(\.id).joined(separator: ","))",
            "playlists:\(content.playlists.prefix(10).map { $0.id.uuidString }.joined(separator: ","))",
            "rank:\(content.ranking.prefix(10).map { $0.id.uuidString }.joined(separator: ","))",
            "order:\(sectionOrder.map(\.rawValue).joined(separator: ","))",
        ].joined(separator: "|")
    }

    @ViewBuilder
    private func homeSection(
        _ section: HomeSection,
        mode: HomeLayoutMode,
        contentWidth: CGFloat,
        centerLeftPad: CGFloat,
        centerRightPad: CGFloat,
        accentColor: Color,
        titleColor: Color,
        subtitleColor: Color,
        tertiaryColor: Color
    ) -> some View {
        switch section {
        case .featured:
            if !HomeDebugFlags.disableHero, let heroTrack = content.hero {
                VStack(alignment: .leading, spacing: 14) {
                    Text(section.title)
                        .font(.system(size: mode.sectionTitleFontSize, weight: .semibold))
                        .foregroundStyle(titleColor)

                    HomeHeroView(
                        track: heroTrack,
                        containerWidth: contentWidth,
                        mode: mode,
                        onSwitchTrack: actions.switchHero
                    )
                }
                .padding(.leading, centerLeftPad)
                .padding(.trailing, centerRightPad)
            }

        case .artists:
            if !HomeDebugFlags.disableArtists, !content.artists.isEmpty {
                HomeArtistsSection(
                    artists: content.artists,
                    mode: mode,
                    centerLeftPad: centerLeftPad,
                    centerRightPad: centerRightPad,
                    titleColor: titleColor,
                    subtitleColor: subtitleColor
                )
            }

        case .albums:
            if !HomeDebugFlags.disableAlbums, !content.albums.isEmpty {
                HomeAlbumsSection(
                    albums: content.albums,
                    mode: mode,
                    centerLeftPad: centerLeftPad,
                    centerRightPad: centerRightPad,
                    titleColor: titleColor,
                    subtitleColor: subtitleColor
                )
            }

        case .playlists:
            if !HomeDebugFlags.disablePlaylists, !content.playlists.isEmpty {
                HomePlaylistsSection(
                    playlists: content.playlists,
                    mode: mode,
                    titleColor: titleColor,
                    subtitleColor: subtitleColor
                )
                .padding(.leading, centerLeftPad)
                .padding(.trailing, centerRightPad)
            }

        case .listeningFootprint:
            if !HomeDebugFlags.disableInsights {
                HomeInsightsSection(
                    stats: content.stats,
                    ranking: content.ranking,
                    dailyListening: content.dailyListening,
                    mode: mode,
                    containerWidth: contentWidth,
                    centerLeftPad: centerLeftPad,
                    centerRightPad: centerRightPad,
                    accentColor: accentColor,
                    titleColor: titleColor,
                    subtitleColor: subtitleColor,
                    tertiaryColor: tertiaryColor
                )
            }
        }
    }

    private func emptyLibraryView(theme: HomeThemeSnapshot) -> some View {
        centerPaneContainer {
            VStack(spacing: 12) {
                Image(systemName: "music.note.house")
                    .font(.system(size: 48, weight: .light))
                    .foregroundStyle(theme.foregroundPalette.secondaryColor)
                Text("没有歌曲待导入")
                    .font(.title3)
                    .foregroundStyle(theme.foregroundPalette.secondaryColor)
                Text("从 Finder 拖入音乐，或使用工具栏的导入按钮")
                    .font(.callout)
                    .foregroundStyle(theme.foregroundPalette.tertiaryColor)
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, 24)
        }
    }

    private func externalBrandEmptyView(theme: HomeThemeSnapshot) -> some View {
        centerPaneContainer {
            VStack(spacing: 6) {
                Text(verbatim: "Muci")
                    .font(.system(size: 28, weight: .bold, design: .rounded))
                    .tracking(-0.4)
                    .foregroundStyle(theme.foregroundPalette.secondaryColor)
                Text(verbatim: "Where words fail, music speaks.")
                    .font(.system(size: 13, weight: .ultraLight))
                    .tracking(0.3)
                    .foregroundStyle(theme.foregroundPalette.tertiaryColor)
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, 24)
        }
    }

    private func footer(theme: HomeThemeSnapshot) -> some View {
        VStack(spacing: 8) {
            if !settings.homeMottoText.isEmpty {
                Text(verbatim: settings.homeMottoText)
                    .font(.system(size: 20, weight: .ultraLight))
                    .foregroundStyle(theme.foregroundPalette.secondaryColor)
            }
            if !settings.homeMottoTranslation.isEmpty {
                Text(verbatim: settings.homeMottoTranslation)
                    .font(.system(.callout, weight: .ultraLight))
                    .foregroundStyle(theme.foregroundPalette.tertiaryColor)
            }
            if !settings.homeMottoNote.isEmpty {
                Text(verbatim: settings.homeMottoNote)
                    .font(.system(.caption2, weight: .ultraLight))
                    .tracking(0.8)
                    .foregroundStyle(theme.foregroundPalette.quaternaryColor)
                    .padding(.top, 4)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.top, 36)
        .padding(.bottom, 24)
    }
}

/// A deliberately low-frequency theme bridge for Home.
///
/// ThemeStore is a coarse ObservableObject: artwork extraction publishes
/// several values while the transport transition is still settling. Home
/// does not need each intermediate palette, so this reader keeps the last
/// snapshot for the current switch and adopts the newest one only after a
/// quiet interval. The observer is a child of HomeView; the scroll/content
/// root therefore does not get rebuilt for every palette publication.
private struct HomeThemeSnapshot: Equatable {
    let semanticPalette: SemanticPalette

    var accentColor: Color {
        ColorRenderingAdapter.makeSwiftUIColor(semanticPalette.globalAccent)
    }

    var foregroundPalette: AppForegroundPalette {
        semanticPalette.appForeground
    }
}

@MainActor
private struct HomeThemeSnapshotReader<Content: View>: View {
    @State private var snapshot: HomeThemeSnapshot
    private let content: (HomeThemeSnapshot) -> Content

    init(@ViewBuilder content: @escaping (HomeThemeSnapshot) -> Content) {
        self.content = content
        _snapshot = State(
            initialValue: HomeThemeSnapshot(
                semanticPalette: ThemeStore.shared.semanticPalette
            )
        )
    }

    var body: some View {
        // ThemeStore is an ObservableObject: every @Published write during a
        // track switch invalidates its observers. Only the small observer
        // below subscribes, so those writes no longer re-run the whole Home
        // content closure; Home rebuilds once, when the snapshot changes.
        content(snapshot)
            .background {
                HomeThemeGenerationObserver(snapshot: $snapshot)
            }
    }
}

@MainActor
private struct HomeThemeGenerationObserver: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Binding var snapshot: HomeThemeSnapshot

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .task(id: themeStore.themeGeneration) {
                // Coalesce artwork changes, but never hold the previous
                // appearance's foregrounds over a newly switched background.
                if snapshot.semanticPalette.scheme == themeStore.semanticPalette.scheme {
                    do {
                        try await Task.sleep(for: .milliseconds(700))
                    } catch {
                        return
                    }
                }
                guard !Task.isCancelled else { return }

                let next = HomeThemeSnapshot(
                    semanticPalette: themeStore.semanticPalette
                )
                guard next != snapshot else { return }
                snapshot = next
            }
    }
}


// MARK: - Layout Mode

enum HomeLayoutMode: Hashable {
    case wide      // >= 980
    case medium    // 720..<980
    case compact   // 560..<720
    case narrow    // < 560

    static func mode(for width: CGFloat) -> HomeLayoutMode {
        if width >= 980 { return .wide }
        if width >= 720 { return .medium }
        if width >= 560 { return .compact }
        return .narrow
    }

    static func from(_ bucket: HomeWindowLayoutState.DiscreteSnapshot.ModeBucket) -> HomeLayoutMode {
        switch bucket {
        case .wide:    return .wide
        case .medium:  return .medium
        case .compact: return .compact
        case .narrow:  return .narrow
        }
    }

    var horizontalPadding: CGFloat {
        switch self {
        case .wide:    return 40
        case .medium:  return 32
        case .compact: return 24
        case .narrow:  return 18
        }
    }

    var sectionSpacing: CGFloat {
        switch self {
        case .wide: return 36
        case .medium: return 32
        case .compact: return 26
        case .narrow: return 22
        }
    }

    var sectionTitleFontSize: CGFloat {
        switch self {
        case .wide: return 26
        case .medium: return 24
        case .compact: return 22
        case .narrow: return 21
        }
    }

    // Per-mode pixel sizes for Home Artist / Album rail thumbnails. Each
    // bucket is ≥ cardSize × 2 (covers @2× Retina without scaling artifacts)
    // and 16-px aligned so cache keys land on a stable, finite set — total
    // of 8 derivative variants across both rails regardless of window size.
    var homeArtistRailPixelSide: Int {
        switch self {
        case .wide:    return 288   // circleSize 136 × 2 → 272, rounded to 288
        case .medium:  return 256   // circleSize 120 × 2 → 240, rounded to 256
        case .compact: return 224   // circleSize 104 × 2 → 208, rounded to 224
        case .narrow:  return 192   // circleSize  90 × 2 → 180, rounded to 192
        }
    }

    var homeAlbumRailPixelSide: Int {
        switch self {
        case .wide:    return 336   // cardSize 164 × 2 → 328, rounded to 336
        case .medium:  return 304   // cardSize 146 × 2 → 292, rounded to 304
        case .compact: return 256   // cardSize 124 × 2 → 248, rounded to 256
        case .narrow:  return 224   // cardSize 110 × 2 → 220, rounded to 224
        }
    }
}
