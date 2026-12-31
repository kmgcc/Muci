//
//  CollectionListRows.swift
//  kmgccc_player
//
//  Rows of the All Playlists, All Albums and All Artists pages. They show plain values;
//  the page says how to load the cover, so a library of either format
//  can fill them. Without `onEdit` / `onDelete` those menu items are left out.
//

import AppKit
import MotionKit
import MuciInterface
import MuciModels
import SwiftUI

struct PlaylistListRow: View {
    let name: String
    let description: String
    let trackCount: Int
    let durationSeconds: Double
    var serverName: String?
    let artworkIdentity: String
    let loadArtwork: () async -> NSImage?
    var titleColor: Color = .primary
    var subtitleColor: Color = .secondary
    var metaColor: Color = Color.secondary.opacity(0.7)
    var enableSecondaryInteractions = true
    let onOpen: () -> Void
    let onPlay: () -> Void
    var onDelete: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @State private var image: NSImage?
    @State private var isHovering = false

    private let artworkSize: CGFloat = 60
    private let cornerRadius: CGFloat = 10

    var body: some View {
        CollectionListRowFrame(
            isHovering: $isHovering,
            enableSecondaryInteractions: enableSecondaryInteractions,
            onOpen: onOpen,
            menu: { menuItems },
            subtitleColor: subtitleColor
        ) {
            artworkView
            textBlock
        }
        .task(id: artworkIdentity) {
            if let loaded = await loadArtwork() { image = loaded }
        }
    }

    @ViewBuilder
    private var menuItems: some View {
        Button(action: onOpen) {
            Label("打开播放列表", systemImage: "music.note.list")
        }
        Button(action: onPlay) {
            Label("播放该播放列表", systemImage: "play.fill")
        }
        if let onDelete {
            Divider()
            Button(role: .destructive, action: onDelete) {
                Label(NSLocalizedString("edit.playlist.delete", comment: ""), systemImage: "trash")
                    .labelStyle(.titleOnly)
            }
        }
    }

    private var artworkView: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                ArtworkPlaceholderView(
                    size: artworkSize,
                    cornerRadius: cornerRadius,
                    clipShape: .continuous,
                    iconSize: 22,
                    iconOpacity: 0.0,
                    themeColor: Color.primary.opacity(0.04)
                )
            }
        }
        .motionAnimation(.microInteraction, value: image != nil)
        .frame(width: artworkSize, height: artworkSize)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .shadow(
            color: .black.opacity(colorScheme == .dark ? 0.3 : 0.1),
            radius: 4, y: 2
        )
    }

    private var textBlock: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(titleColor)
                .lineLimit(1)
            if !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(description)
                    .font(.system(size: 12))
                    .foregroundStyle(subtitleColor)
                    .lineLimit(1)
            }
            HStack(spacing: 8) {
                Text("\(trackCount) 首歌曲")
                if durationSeconds > 0 {
                    Text(Self.formattedDuration(durationSeconds))
                }
                if let serverName {
                    Label(serverName, systemImage: "server.rack")
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(metaColor)
            .lineLimit(1)
        }
    }

    static func formattedDuration(_ seconds: Double) -> String {
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        if h > 0 { return "\(h) 小时 \(m) 分" }
        return "\(m) 分"
    }
}

struct AlbumListRow: View {
    let title: String
    let artist: String
    let trackCount: Int
    let year: Int?
    /// Changes when the cover does; the cover loads again.
    let artworkIdentity: String
    let loadArtwork: () async -> NSImage?
    var titleColor: Color = .primary
    var subtitleColor: Color = .secondary
    var metaColor: Color = Color.secondary.opacity(0.7)
    var enableSecondaryInteractions = true
    let onOpen: () -> Void
    var onEdit: (() -> Void)?
    var onDelete: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @State private var image: NSImage?
    @State private var isHovering = false

    static let artworkPixelSide = 132
    private let artworkSize: CGFloat = 60
    private let cornerRadius: CGFloat = 10

    var body: some View {
        CollectionListRowFrame(
            isHovering: $isHovering,
            enableSecondaryInteractions: enableSecondaryInteractions,
            onOpen: onOpen,
            menu: { menuItems },
            subtitleColor: subtitleColor
        ) {
            artworkView
            textBlock
        }
        .task(id: artworkIdentity) { image = await loadArtwork() }
    }

    @ViewBuilder
    private var menuItems: some View {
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

    private var artworkView: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                ArtworkPlaceholderView(
                    size: artworkSize,
                    cornerRadius: cornerRadius,
                    clipShape: .continuous,
                    iconSize: 22,
                    iconOpacity: 0.0,
                    themeColor: Color.primary.opacity(0.04)
                )
            }
        }
        .motionAnimation(.microInteraction, value: image != nil)
        .frame(width: artworkSize, height: artworkSize)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .shadow(
            color: .black.opacity(colorScheme == .dark ? 0.3 : 0.1),
            radius: 4, y: 2
        )
    }

    private var textBlock: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(titleColor)
                .lineLimit(1)
            Text(artist)
                .font(.system(size: 12))
                .foregroundStyle(subtitleColor)
                .lineLimit(1)
            HStack(spacing: 8) {
                Text("\(trackCount) 首歌曲")
                if let year, year > 0 {
                    Text(String(year))
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(metaColor)
            .lineLimit(1)
        }
    }
}

struct ArtistListRow: View {
    let name: String
    let trackCount: Int
    let albumCount: Int
    let artworkIdentity: String
    let loadArtwork: () async -> NSImage?
    var titleColor: Color = .primary
    var subtitleColor: Color = .secondary
    var enableSecondaryInteractions = true
    let onOpen: () -> Void
    var onEdit: (() -> Void)?
    var onDelete: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @State private var image: NSImage?
    @State private var isHovering = false

    static let artworkPixelSide = 132
    private let artworkSize: CGFloat = 60

    var body: some View {
        CollectionListRowFrame(
            isHovering: $isHovering,
            enableSecondaryInteractions: enableSecondaryInteractions,
            onOpen: onOpen,
            menu: { menuItems },
            subtitleColor: subtitleColor
        ) {
            artworkView
            textBlock
        }
        .task(id: artworkIdentity) { image = await loadArtwork() }
    }

    @ViewBuilder
    private var menuItems: some View {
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

    private var artworkView: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                ArtworkPlaceholderView(
                    size: artworkSize,
                    cornerRadius: artworkSize / 2,
                    clipShape: .circle,
                    iconSize: 22,
                    iconOpacity: 0.0,
                    themeColor: Color.primary.opacity(0.04)
                )
            }
        }
        .motionAnimation(.microInteraction, value: image != nil)
        .frame(width: artworkSize, height: artworkSize)
        .clipShape(Circle())
        .shadow(
            color: .black.opacity(colorScheme == .dark ? 0.3 : 0.1),
            radius: 4, y: 2
        )
    }

    private var textBlock: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(titleColor)
                .lineLimit(1)
            HStack(spacing: 8) {
                Text("\(trackCount) 首歌曲")
                if albumCount > 0 {
                    Text("\(albumCount) 张专辑")
                }
            }
            .font(.system(size: 12))
            .foregroundStyle(subtitleColor)
            .lineLimit(1)
        }
    }
}

/// The shared row shell: hover background, tap to open, the trailing menu
/// and the same items on right click.
private struct CollectionListRowFrame<Menu: View, Content: View>: View {
    @Binding var isHovering: Bool
    let enableSecondaryInteractions: Bool
    let onOpen: () -> Void
    @ViewBuilder let menu: () -> Menu
    let subtitleColor: Color
    @ViewBuilder let content: () -> Content

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 14) {
            content()
            Spacer(minLength: 8)
            trailingActions
        }
        .padding(.leading, 12)
        .padding(
            .trailing,
            max(0, 12 - (Constants.Layout.TrackRow.trailingMenuHitSize - 13) / 2)
        )
        .padding(.vertical, 8)
        .frame(minHeight: 76)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isHovering
                      ? Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.04)
                      : Color.clear)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            guard enableSecondaryInteractions else { return }
            onOpen()
        }
        .onHover { isHovering = enableSecondaryInteractions && $0 }
        .contextMenuWithVisibleIcons {
            if enableSecondaryInteractions {
                menu()
            }
        }
    }

    private var trailingActions: some View {
        SwiftUI.Menu {
            menu()
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(subtitleColor)
                .frame(
                    width: Constants.Layout.TrackRow.trailingMenuHitSize,
                    height: Constants.Layout.TrackRow.trailingMenuHitSize
                )
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(
            width: Constants.Layout.TrackRow.trailingMenuHitSize,
            height: Constants.Layout.TrackRow.trailingMenuHitSize
        )
        .opacity(isHovering ? 1 : 0.4)
        .disabled(!enableSecondaryInteractions)
        .allowsHitTesting(enableSecondaryInteractions)
    }
}
