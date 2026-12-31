//
//  FullscreenQueueView.swift
//  myPlayer2
//
//  kmgccc_player - Fullscreen Queue View
//  Displays current playback queue in fullscreen mode.
//  Uses the same Liquid Glass material system as FullscreenMiniPlayerView.
//

import MotionKit
import MuciInterface
import MuciLibraryPages
import MuciModels
import MuciPlayer
import MuciSkins
import MuciTheme
import PopupKit
import SwiftUI

// MARK: - Fullscreen Queue View

/// Queue view for fullscreen player with Liquid Glass styling
struct FullscreenQueueView: View {
    @Environment(\.libraryTrackActions) private var trackActions
    private struct TrackSnapshot: Equatable {
        let id: UUID
        let title: String
        let artist: String
        let duration: Double
    }

    let tracks: [Track]
    private let trackSnapshots: [TrackSnapshot]
    let currentQueueIndex: Int?
    let playbackMode: PlaybackOrderMode
    let glassStyle: FullscreenControlsGlassStyle
    let foregroundProfile: FullscreenOverlayForegroundProfile
    let scale: CGFloat
    let visibleHeight: CGFloat
    let onTrackTap: (Int, UUID) -> Void

    @State private var hasPerformedInitialScroll = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.motionTokens) private var motionTokens
    @Environment(\.motionPolicy) private var configuredMotionPolicy

    init(
        tracks: [Track],
        currentQueueIndex: Int?,
        playbackMode: PlaybackOrderMode,
        glassStyle: FullscreenControlsGlassStyle,
        foregroundProfile: FullscreenOverlayForegroundProfile,
        scale: CGFloat = 1.0,
        visibleHeight: CGFloat = 600,
        onTrackTap: @escaping (Int, UUID) -> Void
    ) {
        self.tracks = tracks
        // Snapshot value fields at init so Equatable catches in-place Track mutations.
        self.trackSnapshots = tracks.map {
            TrackSnapshot(id: $0.id, title: $0.title, artist: $0.artist, duration: $0.duration)
        }
        self.currentQueueIndex = currentQueueIndex
        self.playbackMode = playbackMode
        self.glassStyle = glassStyle
        self.foregroundProfile = foregroundProfile
        self.scale = scale
        self.visibleHeight = visibleHeight
        self.onTrackTap = onTrackTap
    }

    // MARK: - Layout Constants (all scale-aware)

    /// Panel width - wider for more comfortable content display
    private var panelWidth: CGFloat { 520 * scale }

    /// Panel height - expanded downward to show more items, keeping top position stable
    private var panelHeight: CGFloat { min(visibleHeight * 0.92, 660 * scale) }

    /// Corner radius - macOS 26 standard window corner radius (28pt at base scale)
    /// Matches the large-radius floating window treatment used by app dialogs.
    private var cornerRadius: CGFloat { 28 * scale }

    /// Content padding inside panel - increased for more breathing room
    private var contentPadding: CGFloat { 28 * scale }

    /// Row height for queue items
    private var rowHeight: CGFloat { 58 * scale }

    /// Artwork size in each row
    private var artworkSize: CGFloat { 44 * scale }

    /// Spacing between rows
    private var rowSpacing: CGFloat { 4 * scale }

    private static let scrollCoordinateSpaceName = "fullscreen.queue.scroll"

    // MARK: - Title Text (mode-appropriate Chinese labels)

    private var titleText: String {
        switch playbackMode {
        case .sequence:
            return "播放列表"
        case .shuffle:
            return "随机队列"
        case .repeatOne:
            return "单曲循环队列"
        case .stopAfterTrack:
            return "当前队列"
        }
    }


    var body: some View {
        VStack(spacing: 0) {
            // Title header
            titleHeader
                .padding(.horizontal, contentPadding)
                .padding(.top, contentPadding)
                .padding(.bottom, 12 * scale)

            // Track list
            trackList
                .padding(.horizontal, contentPadding)
                .padding(.bottom, contentPadding)
        }
        .frame(width: panelWidth, height: panelHeight, alignment: .top)
        .liquidGlassRect(
            cornerRadius: cornerRadius,
            colorScheme: glassStyle.colorScheme,
            accentColor: glassStyle.accentColor,
            prominence: .prominent,
            materialStyle: glassStyle.materialStyle,
            isFloating: true
        )
        .environment(\.colorScheme, glassStyle.colorScheme)
    }

    // MARK: - Title Header

    private var titleHeader: some View {
        HStack(spacing: 10 * scale) {
            // Mode icon
            Image(systemName: modeIcon)
                .font(.system(size: 14 * scale, weight: .semibold))
                .foregroundStyle(secondaryForegroundColor)

            Text(titleText)
                .font(.system(size: 16 * scale, weight: .semibold))
                .foregroundStyle(primaryForegroundColor)

            Spacer()

            Text("\(tracks.count) 首")
                .font(.system(size: 13 * scale, weight: .medium))
                .foregroundStyle(secondaryForegroundColor)
        }
    }

    /// Soft alpha fade height applied dynamically at scrolled edges
    private var listEdgeFadeHeight: CGFloat { 18 * scale }

    /// The scroller sits in the panel's own margin.
    private var scrollbarGutter: CGFloat { min(ScrollbarGutter.width, contentPadding) }

    // MARK: - Track List

    private var trackList: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(spacing: rowSpacing) {
                    ForEach(tracks.indices, id: \.self) { index in
                        let track = tracks[index]
                        let snapshot = trackSnapshots[index]
                        QueueRow(
                            trackID: snapshot.id,
                            title: snapshot.title,
                            artist: snapshot.artist,
                            duration: snapshot.duration,
                            isPlaying: index == currentQueueIndex,
                            textPalette: textPalette,
                            scale: scale,
                            artworkSize: artworkSize,
                            rowHeight: rowHeight
                        )
                        .id(index)
                        .onTapGesture {
                            onTrackTap(index, snapshot.id)
                        }
                        .libraryTrackDrag(title: snapshot.title, cards: { _ in [TrackRowModel(dragCard: track)] }) {
                            LibraryTrackDragPayload(sessionID: trackActions.dragSessionID, trackIDs: [snapshot.id])
                        }
                    }
                }
                .scrollbarContentInset(scrollbarGutter)
            }
            .coordinateSpace(name: Self.scrollCoordinateSpaceName)
            .modifier(
                ScrollEdgeFadeTrackingMask(
                    topFadeHeight: listEdgeFadeHeight,
                    bottomFadeHeight: listEdgeFadeHeight
                )
            )
            .scrollbarViewport(outset: scrollbarGutter)
            .onAppear {
                revealCurrentTrack(using: proxy, animated: false)
                hasPerformedInitialScroll = true
            }
            .onChange(of: currentQueueIndex) { _, _ in
                guard hasPerformedInitialScroll else { return }
                revealCurrentTrack(using: proxy, animated: true)
            }
            .onChange(of: tracks.map(\.id)) { oldTrackIDs, newTrackIDs in
                handleTrackIDsChange(
                    oldTrackIDs: oldTrackIDs,
                    newTrackIDs: newTrackIDs,
                    using: proxy
                )
            }
        }
    }

    // MARK: - Mode Icon

    private var modeIcon: String {
        switch playbackMode {
        case .shuffle:
            return "shuffle"
        case .sequence:
            return "list.bullet"
        case .repeatOne:
            return "repeat.1"
        case .stopAfterTrack:
            return "pause.circle"
        }
    }

    private var primaryForegroundColor: Color {
        foregroundProfile.primaryColor
    }

    private var secondaryForegroundColor: Color {
        foregroundProfile.secondaryColor
    }

    private var tertiaryForegroundColor: Color {
        foregroundProfile.tertiaryColor
    }

    private var hoverFillColor: Color {
        foregroundProfile.primaryColor.opacity(0.08)
    }

    private var textPalette: FullscreenQueueTextPalette {
        FullscreenQueueTextPalette(
            primary: primaryForegroundColor,
            secondary: secondaryForegroundColor,
            tertiary: tertiaryForegroundColor,
            hoverFill: hoverFillColor
        )
    }

    private var queueScrollAnimation: Animation? {
        let policy = configuredMotionPolicy.resolving(
            accessibilityReduceMotion: reduceMotion
        )
        return policy.animation(for: motionTokens[.navigation])
    }

    private func scrollToTrack(
        _ index: Int,
        using proxy: ScrollViewProxy,
        animated: Bool
    ) {
        DispatchQueue.main.async {
            guard tracks.indices.contains(index) else { return }

            if animated {
                withAnimation(queueScrollAnimation) {
                    proxy.scrollTo(index, anchor: UnitPoint(x: 0.5, y: 0.14))
                }
            } else {
                proxy.scrollTo(index, anchor: UnitPoint(x: 0.5, y: 0.14))
            }
        }
    }

    private func revealCurrentTrack(using proxy: ScrollViewProxy, animated: Bool) {
        guard let currentQueueIndex else { return }
        scrollToTrack(currentQueueIndex, using: proxy, animated: animated)
    }

    private func handleTrackIDsChange(
        oldTrackIDs: [UUID],
        newTrackIDs: [UUID],
        using proxy: ScrollViewProxy
    ) {
        let trigger = classifyQueueMutation(from: oldTrackIDs, to: newTrackIDs)

        guard hasPerformedInitialScroll else { return }
        guard trigger == .queueRebuildOrReplace else { return }
        revealCurrentTrack(using: proxy, animated: true)
    }

    private func classifyQueueMutation(
        from oldTrackIDs: [UUID],
        to newTrackIDs: [UUID]
    ) -> QueueScrollTrigger {
        guard oldTrackIDs != newTrackIDs else { return .none }
        guard !oldTrackIDs.isEmpty else { return .queueRebuildOrReplace }

        if newTrackIDs.count > oldTrackIDs.count,
           Array(newTrackIDs.prefix(oldTrackIDs.count)) == oldTrackIDs {
            return .queueAppend
        }

        return .queueRebuildOrReplace
    }
}

private enum QueueScrollTrigger: Equatable {
    case none
    case queueAppend
    case queueRebuildOrReplace
}

private struct FullscreenQueueTextPalette {
    let primary: Color
    let secondary: Color
    let tertiary: Color
    let hoverFill: Color
}

// MARK: - Queue Row

private struct QueueRow: View {
    @Environment(AppSettings.self) private var settings
    let trackID: UUID
    let title: String
    let artist: String
    let duration: Double
    let isPlaying: Bool
    let textPalette: FullscreenQueueTextPalette
    let scale: CGFloat
    let artworkSize: CGFloat
    let rowHeight: CGFloat

    @State private var isHovering = false

    var body: some View {
        QueueTrackArtworkContent(
            trackID: trackID, side: artworkSize, tintMode: settings.artworkTintMode
        ) { artworkImage, artworkTintColor in
            HStack(spacing: 12 * scale) {
                // Artwork
                artworkView(artworkImage, tintColor: artworkTintColor)
                    .frame(width: artworkSize, height: artworkSize)

                // Track info
                VStack(alignment: .leading, spacing: 2 * scale) {
                    SeamlessMarqueeText(
                        text: title,
                        fontSize: 14 * scale,
                        fontWeight: isPlaying ? .semibold : .medium,
                        color: artworkTintColor ?? (isPlaying ? currentRowForegroundColor : textPalette.primary),
                        shouldAnimate: isPlaying
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Text(artistText)
                        .font(.system(size: 12 * scale, weight: .regular))
                        .foregroundStyle(artworkTintColor?.opacity(0.78) ?? textPalette.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                // Playing indicator or duration
                if isPlaying {
                    Image(systemName: "speaker.wave.2.fill")
                        .font(.system(size: 12 * scale, weight: .medium))
                        .foregroundStyle(artworkTintColor ?? currentRowForegroundColor)
                        .frame(width: 24 * scale)
                } else {
                    Text(formatDuration(duration))
                        .font(.system(size: 12 * scale, weight: .medium))
                        .foregroundStyle(artworkTintColor?.opacity(0.62) ?? textPalette.tertiary)
                        .monospacedDigit()
                }
            }
            .padding(.horizontal, 12 * scale)
            .frame(height: rowHeight)
            .background(
                RoundedRectangle(cornerRadius: 8 * scale)
                    .fill(backgroundFill)
            )
            .contentShape(Rectangle())
            .onHover { hovering in
                isHovering = hovering
            }
        }
    }

    // MARK: - Artwork View

    @ViewBuilder
    private func artworkView(_ artworkImage: NSImage?, tintColor: Color?) -> some View {
        if let artworkImage {
            Image(nsImage: artworkImage)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: artworkSize, height: artworkSize)
                .clipShape(RoundedRectangle(cornerRadius: 6 * scale, style: .continuous))
        } else {
            ArtworkPlaceholderView.queueRow(
                artworkSize: 44,
                scale: scale,
                themeColor: tintColor ?? (isPlaying ? currentRowForegroundColor : textPalette.secondary)
            )
        }
    }

    // MARK: - Background Fill

    private var backgroundFill: Color {
        if isPlaying {
            return currentRowForegroundColor.opacity(0.14)
        }
        return isHovering ? textPalette.hoverFill : Color.clear
    }

    private var currentRowForegroundColor: Color {
        textPalette.primary
    }

    // MARK: - Artist Text

    private var artistText: String {
        artist.isEmpty ? "未知艺人" : artist
    }

    // MARK: - Format Duration

    private func formatDuration(_ duration: Double) -> String {
        let totalSeconds = Int(duration)
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

extension FullscreenQueueView: Equatable {
    static func == (lhs: FullscreenQueueView, rhs: FullscreenQueueView) -> Bool {
        lhs.currentQueueIndex == rhs.currentQueueIndex
            && lhs.playbackMode == rhs.playbackMode
            && lhs.glassStyle.colorScheme == rhs.glassStyle.colorScheme
            && lhs.glassStyle.materialStyle == rhs.glassStyle.materialStyle
            && lhs.foregroundProfile == rhs.foregroundProfile
            && lhs.scale == rhs.scale
            && lhs.visibleHeight == rhs.visibleHeight
            && lhs.trackSnapshots == rhs.trackSnapshots
    }
}

// MARK: - Preview

#Preview("Fullscreen Queue View - Fixed Dark") {
    let tracks = [
        Track(title: "Blinding Lights", artist: "The Weeknd", album: "After Hours", duration: 200),
        Track(title: "Save Your Tears", artist: "The Weeknd", album: "After Hours", duration: 215),
        Track(title: "Levitating", artist: "Dua Lipa", album: "Future Nostalgia", duration: 203),
        Track(title: "Peaches", artist: "Justin Bieber", album: "Justice", duration: 198),
        Track(title: "Good 4 U", artist: "Olivia Rodrigo", album: "SOUR", duration: 178),
        Track(title: "Montero", artist: "Lil Nas X", album: "Montero", duration: 137),
        Track(title: "Kiss Me More", artist: "Doja Cat", album: "Planet Her", duration: 208),
    ]

    FullscreenQueueView(
        tracks: tracks,
        currentQueueIndex: 0,
        playbackMode: .shuffle,
        glassStyle: FullscreenControlsGlassStyle(
            colorScheme: .dark,
            accentColor: ThemeStore.shared.accentColor,
            materialStyle: .clear
        ),
        foregroundProfile: FullscreenOverlayForegroundProfile(
            primary: .white,
            isDarkForeground: false
        ),
        scale: 1.0,
        visibleHeight: 650,
        onTrackTap: { _, _ in }
    )
    .environmentObject(ThemeStore.shared)
    .frame(width: 700, height: 800)
    .background(Color.black)
}
