//
//  HomeArtistsSection.swift
//  myPlayer2
//
//  Horizontal scrolling artist circles for the Home page.
//
//  Section title aligns inside the center column; the carousel viewport
//  spans the full window width with the first circle anchored at the
//  center column's left edge.
//

import AppKit
import MotionKit
import MuciInterface
import MuciPlayer
import MuciSkins
import SwiftUI

struct HomeArtistsSection: View {
    let artists: [HomeArtistItem]
    var mode: HomeLayoutMode = .wide
    let centerLeftPad: CGFloat
    let centerRightPad: CGFloat
    var titleColor: Color = Color.primary
    var subtitleColor: Color = Color.secondary

    @Environment(\.homeActions) private var actions

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionHeader
                .padding(.leading, centerLeftPad)
                .padding(.trailing, centerRightPad)
            carousel
        }
    }

    @ViewBuilder
    private var carousel: some View {
        HorizontalFadeScrollContainer(
            spacing: rowSpacing,
            fadeWidth: 0,
            verticalPadding: 22,
            leadingScrollPadding: centerLeftPad + 4,
            trailingScrollPadding: max(4, centerRightPad - 8),
            showsEdgeFade: false,
            showsScrollButtons: true,
            scrollButtonLeadingInset: centerLeftPad + 8,
            scrollButtonTrailingInset: max(12, centerRightPad + 8)
        ) {
            ForEach(artists) { artist in
                HomeArtistCircle(
                    artist: artist,
                    mode: mode,
                    titleColor: titleColor,
                    onOpen: { actions.open(.artist(artist.id)) },
                    onPlay: { actions.playArtist(artist.id) },
                    onEdit: actions.editArtist.map { edit in { edit(artist.id) } },
                    onDelete: actions.deleteArtist.map { delete in { delete(artist.id) } }
                )
            }
        }
    }

    private var circleSize: CGFloat {
        switch mode {
        case .wide:    return 136
        case .medium:  return 120
        case .compact: return 104
        case .narrow:  return 90
        }
    }

    private var rowSpacing: CGFloat {
        switch mode {
        case .wide:    return 16
        case .medium:  return 12
        case .compact: return 10
        case .narrow:  return 10
        }
    }

    private var sectionHeader: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("艺人")
                .font(.system(size: mode.sectionTitleFontSize, weight: .semibold))
                .foregroundStyle(titleColor)
            Spacer()
            viewAllButton
        }
    }

    private var viewAllButton: some View {
        Button {
            actions.open(.allArtists)
        } label: {
            HStack(spacing: 2) {
                Text("查看全部")
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(subtitleColor)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Artist circle

private struct HomeArtistCircle: View {
    let artist: HomeArtistItem
    let mode: HomeLayoutMode
    var titleColor: Color = Color.primary
    let onOpen: () -> Void
    let onPlay: () -> Void
    let onEdit: (() -> Void)?
    let onDelete: (() -> Void)?

    @Environment(\.homeActions) private var actions
    @State private var image: NSImage?
    @Environment(\.colorScheme) private var colorScheme

    init(
        artist: HomeArtistItem,
        mode: HomeLayoutMode,
        titleColor: Color = Color.primary,
        onOpen: @escaping () -> Void,
        onPlay: @escaping () -> Void,
        onEdit: (() -> Void)?,
        onDelete: (() -> Void)?
    ) {
        self.artist = artist
        self.mode = mode
        self.titleColor = titleColor
        self.onOpen = onOpen
        self.onPlay = onPlay
        self.onEdit = onEdit
        self.onDelete = onDelete
        _image = State(
            initialValue: HomeArtworkMemoryStore.shared.cachedImage(
                for: HomeArtworkMemoryStore.artistKey(
                    identity: artist.artworkIdentity,
                    pixelSide: mode.homeArtistRailPixelSide
                )
            )
        )
    }

    private var circleSize: CGFloat {
        switch mode {
        case .wide:    return 136
        case .medium:  return 120
        case .compact: return 104
        case .narrow:  return 90
        }
    }

    private var titleFontSize: CGFloat {
        switch mode {
        case .wide, .medium: return 14
        case .compact:       return 13
        case .narrow:        return 12
        }
    }

    var body: some View {
        VStack(spacing: mode == .narrow ? 8 : 12) {
            Group {
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    ArtworkPlaceholderView(
                        size: circleSize,
                        clipShape: .circle,
                        iconSize: 28,
                        iconOpacity: 0.0,
                        themeColor: Color.primary.opacity(0.04)
                    )
                }
            }
            .motionAnimation(.microInteraction, value: image != nil)
            .frame(width: circleSize, height: circleSize)
            .clipShape(Circle())

            VStack(spacing: 3) {
                Text(artist.name)
                    .font(.system(size: titleFontSize, weight: .semibold))
                    .lineLimit(1)
                    .foregroundStyle(titleColor)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 10)
        .frame(width: circleSize + (mode == .narrow ? 26 : 32))
        // `isFloating: false` drops the per-card drop shadow. Rail cards
        // accumulate ~30 visible shadow passes during scroll, and A/B
        // testing showed disabling that shadow is the dominant perf win
        // (clearly in dark mode where `.clear` glass has no system
        // depth; in light mode `.regular` glass keeps its intrinsic
        // depth treatment, which we keep so the material is unchanged).
        .homeUnifiedGlassCard(
            cornerRadius: 18,
            colorScheme: colorScheme,
            isFloating: false
        )
        .onTapGesture(perform: onOpen)
        .contextMenuWithVisibleIcons {
            Button(action: onPlay) {
                Label("播放该艺人", systemImage: "play.fill")
            }

            Button(action: onOpen) {
                Label("打开艺人", systemImage: "person.crop.circle")
            }
            if let onEdit {
                Button(action: onEdit) {
                    Label("编辑艺人", systemImage: "info.circle")
                }
            }

            if let onDelete {
                Divider()

                Button(role: .destructive, action: onDelete) {
                    Label("删除艺人", systemImage: "trash")
                        .labelStyle(.titleOnly)
                }
            }
        }
        .task(id: artworkKey) {
            // The key carries the entry's update time and cover file, so a
            // cover that lands later replaces the generated placeholder.
            if let cached = HomeArtworkMemoryStore.shared.cachedImage(for: artworkKey) {
                image = cached
                return
            }
            await loadImage()
        }
    }

    private var artworkKey: String {
        HomeArtworkMemoryStore.artistKey(identity: artist.artworkIdentity, pixelSide: mode.homeArtistRailPixelSide)
    }

    /// The artist's cover, or one generated from their tracks' covers.
    private func loadImage() async {
        let key = artworkKey
        guard let loaded = await actions.artwork(.artist(artist.id), mode.homeArtistRailPixelSide) else { return }
        HomeArtworkMemoryStore.shared.store(loaded, for: key)
        guard key == artworkKey else { return }
        image = loaded
    }
}
