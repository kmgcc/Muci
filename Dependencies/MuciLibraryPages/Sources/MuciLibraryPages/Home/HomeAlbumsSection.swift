//
//  HomeAlbumsSection.swift
//  myPlayer2
//
//  Horizontal scrolling album cards for the Home page.
//
//  The section title aligns inside the center column (matching Hero /
//  Playlists / Insights), while the carousel viewport itself spans the
//  full window width — first card aligned with the center column's
//  left edge, items free to scroll past sidebar / right inspector glass.
//  Hits and scroll wheel events route normally because Home now lives
//  in a real full-window layer; there is no mirrored side-strip copy.
//

import AppKit
import MotionKit
import MuciInterface
import MuciPlayer
import MuciSkins
import SwiftUI

struct HomeAlbumsSection: View {
    let albums: [HomeAlbumItem]
    var mode: HomeLayoutMode = .wide
    /// Distance from the window's left edge to where the first card should
    /// sit (sidebar width + horizontal padding inside the center column).
    let centerLeftPad: CGFloat
    /// Distance from the right window edge inwards (right lyrics inspector
    /// width + horizontal padding inside the center column).
    let centerRightPad: CGFloat
    var titleColor: Color = Color.primary
    var subtitleColor: Color = Color.secondary

    @Environment(\.homeActions) private var actions

    private let cardCornerRadius: CGFloat = 16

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
            // First card's leading edge starts at the center column's
            // visual left edge (sidebar width + center horizontal padding).
            leadingScrollPadding: centerLeftPad + 4,
            trailingScrollPadding: max(4, centerRightPad - 8),
            showsEdgeFade: false,
            showsScrollButtons: true,
            scrollButtonLeadingInset: centerLeftPad + 8,
            scrollButtonTrailingInset: max(12, centerRightPad + 8)
        ) {
            ForEach(albums) { album in
                HomeAlbumCard(
                    album: album,
                    mode: mode,
                    titleColor: titleColor,
                    subtitleColor: subtitleColor,
                    onOpen: { actions.open(.album(album.id)) },
                    onPlay: { actions.playAlbum(album.id) },
                    onEdit: actions.editAlbum.map { edit in { edit(album.id) } },
                    onDelete: actions.deleteAlbum.map { delete in { delete(album.id) } }
                )
            }
        }
    }

    private var cardSize: CGFloat {
        switch mode {
        case .wide:    return 164
        case .medium:  return 146
        case .compact: return 124
        case .narrow:  return 110
        }
    }

    private var rowSpacing: CGFloat {
        switch mode {
        case .wide:    return 18
        case .medium:  return 14
        case .compact: return 12
        case .narrow:  return 10
        }
    }

    private var sectionHeader: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("专辑")
                .font(.system(size: mode.sectionTitleFontSize, weight: .semibold))
                .foregroundStyle(titleColor)
            Spacer()
            viewAllButton
        }
    }

    private var viewAllButton: some View {
        Button {
            actions.open(.allAlbums)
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

// MARK: - Album card

private struct HomeAlbumCard: View {
    let album: HomeAlbumItem
    let mode: HomeLayoutMode
    var titleColor: Color = Color.primary
    var subtitleColor: Color = Color.secondary
    let onOpen: () -> Void
    let onPlay: () -> Void
    let onEdit: (() -> Void)?
    let onDelete: (() -> Void)?

    @Environment(\.homeActions) private var actions
    @State private var image: NSImage?
    @Environment(\.colorScheme) private var colorScheme

    init(
        album: HomeAlbumItem,
        mode: HomeLayoutMode,
        titleColor: Color = Color.primary,
        subtitleColor: Color = Color.secondary,
        onOpen: @escaping () -> Void,
        onPlay: @escaping () -> Void,
        onEdit: (() -> Void)?,
        onDelete: (() -> Void)?
    ) {
        self.album = album
        self.mode = mode
        self.titleColor = titleColor
        self.subtitleColor = subtitleColor
        self.onOpen = onOpen
        self.onPlay = onPlay
        self.onEdit = onEdit
        self.onDelete = onDelete
        _image = State(
            initialValue: HomeArtworkMemoryStore.shared.cachedImage(
                for: HomeArtworkMemoryStore.albumKey(
                    identity: album.artworkIdentity,
                    pixelSide: mode.homeAlbumRailPixelSide
                )
            )
        )
    }

    // Outer card geometry. Cover radius is derived so the cover and card
    // form concentric rounded rectangles: innerR = outerR − inset.
    private let outerCornerRadius: CGFloat = 18
    private let cardInset: CGFloat = 10
    private var coverCornerRadius: CGFloat {
        max(0, outerCornerRadius - cardInset)
    }

    private var cardSize: CGFloat {
        switch mode {
        case .wide:    return 164
        case .medium:  return 146
        case .compact: return 124
        case .narrow:  return 110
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
        VStack(alignment: .leading, spacing: mode == .narrow ? 8 : 10) {
            Group {
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    ArtworkPlaceholderView(
                        size: cardSize,
                        cornerRadius: coverCornerRadius,
                        clipShape: .continuous,
                        iconSize: 32,
                        iconOpacity: 0.0,
                        themeColor: Color.primary.opacity(0.04)
                    )
                }
            }
            .motionAnimation(.microInteraction, value: image != nil)
            .frame(width: cardSize, height: cardSize)
            .clipShape(RoundedRectangle(cornerRadius: coverCornerRadius, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(album.title)
                    .font(.system(size: titleFontSize, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(titleColor)

                Text(album.artist)
                    .font(.caption)
                    .foregroundStyle(subtitleColor)
                    .lineLimit(1)
            }
        }
        .padding(cardInset)
        .frame(width: cardSize + cardInset * 2)
        // `isFloating: false` drops the per-card drop shadow — see
        // HomeArtistCircle for the rail-shadow rationale.
        .homeUnifiedGlassCard(
            cornerRadius: outerCornerRadius,
            colorScheme: colorScheme,
            isFloating: false
        )
        .onTapGesture(perform: onOpen)
        .contextMenuWithVisibleIcons {
            Button(action: onPlay) {
                Label("播放该专辑", systemImage: "play.fill")
            }

            Button(action: onOpen) {
                Label("打开专辑", systemImage: "square.stack")
            }
            if let onEdit {
                Button(action: onEdit) {
                    Label("编辑专辑", systemImage: "info.circle")
                }
            }

            if let onDelete {
                Divider()

                Button(role: .destructive, action: onDelete) {
                    Label("删除专辑", systemImage: "trash")
                        .labelStyle(.titleOnly)
                }
            }
        }
        .task(id: artworkKey) {
            if let cached = HomeArtworkMemoryStore.shared.cachedImage(for: artworkKey) {
                image = cached
                return
            }
            await loadImage()
        }
    }

    private var artworkKey: String {
        HomeArtworkMemoryStore.albumKey(identity: album.artworkIdentity, pixelSide: mode.homeAlbumRailPixelSide)
    }

    private func loadImage() async {
        let key = artworkKey
        guard let loaded = await actions.artwork(.album(album.id), mode.homeAlbumRailPixelSide) else { return }
        HomeArtworkMemoryStore.shared.store(loaded, for: key)
        guard key == artworkKey else { return }
        image = loaded
    }
}
