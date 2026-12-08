//
//  StoreDetailHeaderView.swift
//  kmgccc_player
//
//  The header of a v2 playlist, album or artist page: cover, title, the album's
//  artist (opens their page), metadata, the description (opens the
//  reader) and the play button. v1's layout and type; editing returns
//  with the v2 edit commands.
//

import MuciLibraryStore
import SwiftUI

struct StoreDetailHeaderView: View {
    let header: StoreDetailHeader
    let canPlay: Bool
    let onPlay: () -> Void
    let onOpenArtist: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    @Environment(LibraryCacheServices.self) private var cacheServices: LibraryCacheServices?
    @EnvironmentObject private var themeStore: ThemeStore

    @State private var artwork: NSImage?
    @State private var isShowingDescriptionReader = false

    private static let artworkSide = LibraryDetailHeaderMetrics.artworkSide
    private static let visibleDescriptionLineCount = 6
    private var buttonHeight: CGFloat { GlassStyleTokens.headerControlHeight }

    /// Reloads the cover when it, or the name drawn on a placeholder, changes.
    private struct ArtworkKey: Hashable {
        let artwork: String?
        let placeholder: String?
        let title: String
        let pixelSide: Int
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 20) {
            artworkView
                .frame(width: Self.artworkSide, height: Self.artworkSide)
            textColumn
                .transaction { $0.animation = nil }
        }
        .padding(.horizontal, Constants.Layout.listHorizontalPadding + Constants.Layout.TrackRow.horizontalPadding)
        .padding(.vertical, 20)
        .task(id: artworkKey) { await loadArtwork() }
        .sheet(isPresented: $isShowingDescriptionReader) {
            DetailDescriptionReaderSheet(
                title: header.readerTitle,
                systemImage: header.readerSystemImage,
                subtitle: header.readerSubtitle,
                text: header.description,
                artworkImage: artwork,
                isCircleArtwork: header.kind == .artist
            )
            .environmentObject(themeStore)
        }
    }

    // MARK: Artwork

    private var artworkView: some View {
        Group {
            if let artwork {
                Image(nsImage: artwork)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                ArtworkPlaceholderView.header(size: Self.artworkSide, isCircle: header.kind == .artist)
            }
        }
        .clipShape(header.kind == .artist
                   ? AnyShape(Circle())
                   : AnyShape(RoundedRectangle(cornerRadius: 14, style: .continuous)))
    }

    private var pixelSide: Int { Int((Self.artworkSide * displayScale).rounded(.up)) }

    private var artworkKey: ArtworkKey {
        ArtworkKey(artwork: header.artwork?.hash, placeholder: header.placeholderArtwork?.hash,
                   title: header.title, pixelSide: pixelSide)
    }

    /// The original file at the header's size; an artist without a cover
    /// gets one drawn.
    private func loadArtwork() async {
        let side = pixelSide
        var loaded: NSImage?
        if let file = header.artwork, let cacheServices {
            let size = CGSize(width: side, height: side)
            loaded = await ArtworkLoader.loadImage(
                fileURL: file.url,
                cacheKey: ArtworkLoader.fileCacheKey(fileURL: file.url, targetPixelSize: size),
                targetPixelSize: size,
                derivativeStore: cacheServices.artworkDerivativeStore
            )
        } else if header.artwork == nil, header.kind == .artist {
            loaded = await ArtistArtworkGenerator.shared.placeholder(
                artistName: header.title, cover: header.placeholderArtwork, pixelSide: side)
        }
        guard !Task.isCancelled else { return }
        artwork = loaded
    }

    // MARK: Text

    private var palette: AppForegroundPalette { themeStore.appForegroundPalette }

    private var textColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            topContent
                .frame(maxWidth: .infinity, maxHeight: Self.artworkSide - buttonHeight - 14, alignment: .topLeading)
                .clipped()
            Spacer(minLength: 0)
            HeaderPlayButton(canPlay: canPlay, colorScheme: colorScheme, buttonHeight: buttonHeight, action: onPlay)
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: Self.artworkSide, maxHeight: Self.artworkSide,
               alignment: .leading)
    }

    private var topContent: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(header.title)
                .font(.title)
                .fontWeight(.bold)
                .lineLimit(2)
                .foregroundStyle(palette.primaryColor)
            subtitle
            if !header.metadata.isEmpty {
                Text(header.metadata.joined(separator: "   "))
                    .font(.caption)
                    .foregroundStyle(palette.tertiaryColor)
            }
            Spacer().frame(height: 2)
            if !header.description.isEmpty {
                description
            }
        }
    }

    @ViewBuilder
    private var subtitle: some View {
        let text = Text(header.subtitle)
            .font(.callout)
            .foregroundStyle(palette.secondaryColor)
        if let artistID = header.subtitleArtistID {
            Button { onOpenArtist(artistID) } label: { text }
                .buttonStyle(.plain)
        } else {
            text
        }
    }

    private var description: some View {
        AppKitFullTextScrollView(
            text: header.description,
            font: NSFont.preferredFont(forTextStyle: .callout),
            textColor: NSColor(palette.secondaryColor),
            lineSpacing: 0,
            showsVerticalScroller: false,
            onClick: { isShowingDescriptionReader = true }
        )
        .frame(height: descriptionHeight, alignment: .top)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var descriptionHeight: CGFloat {
        let font = NSFont.preferredFont(forTextStyle: .callout)
        let lineHeight = NSLayoutManager().defaultLineHeight(for: font)
        return ceil(lineHeight * CGFloat(Self.visibleDescriptionLineCount) + 1)
    }
}
