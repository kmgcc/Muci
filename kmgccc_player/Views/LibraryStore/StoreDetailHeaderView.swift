//
//  StoreDetailHeaderView.swift
//  kmgccc_player
//
//  The header of a v2 playlist, album or artist page: cover, title, the album's
//  artist (opens their page), metadata, the description (opens the
//  reader), the play button and the edit button. v1's layout and type:
//  a playlist edits its name, description and cover in place; an album
//  or artist opens its information editor.
//

import MuciLibraryStore
import SwiftUI
import UniformTypeIdentifiers

struct StoreDetailHeaderView: View {
    let header: StoreDetailHeader
    let canPlay: Bool
    let onPlay: () -> Void
    let onOpenArtist: (String) -> Void
    /// The page the header heads; nil leaves it read-only.
    var selection: BrowseSelection?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    @Environment(LibraryCacheServices.self) private var cacheServices: LibraryCacheServices?
    @Environment(\.storeLibrarySession) private var session
    @Environment(UIStateViewModel.self) private var uiState: UIStateViewModel?
    @EnvironmentObject private var themeStore: ThemeStore

    @State private var artwork: NSImage?
    @State private var isShowingDescriptionReader = false
    @State private var isEditing = false
    @State private var editTitle = ""
    @State private var editDescription = ""
    @State private var isImportingArtwork = false
    @State private var isArtworkActionInFlight = false
    @State private var infoEditor: InfoEditor?

    private enum InfoEditor: Identifiable {
        case artist(String), album(String)
        var id: String {
            switch self {
            case .artist(let id): "artist-" + id
            case .album(let id): "album-" + id
            }
        }
    }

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
        .sheet(item: $infoEditor) { editor in
            if let session {
                switch editor {
                case .artist(let id):
                    ArtistInfoEditSheet(editor: StoreEntityEditor(session: session), artistID: id)
                        .presentationSizing(.page)
                case .album(let id):
                    AlbumInfoEditSheet(editor: StoreEntityEditor(session: session), albumID: id)
                        .presentationSizing(.page)
                }
            }
        }
        .fileImporter(
            isPresented: $isImportingArtwork,
            allowedContentTypes: [UTType.jpeg, UTType.png, UTType.heic, UTType.tiff],
            allowsMultipleSelection: false
        ) { result in
            importArtwork(result)
        }
        .onChange(of: selection) { isEditing = false }
    }

    // MARK: Artwork

    private var artworkView: some View {
        ZStack(alignment: .bottomTrailing) {
            ZStack {
                Group {
                    if let artwork {
                        Image(nsImage: artwork)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        ArtworkPlaceholderView.header(size: Self.artworkSide, isCircle: header.kind == .artist)
                    }
                }
                .clipShape(artworkClipShape)

                if isArtworkActionInFlight {
                    Rectangle()
                        .fill(.ultraThinMaterial)
                        .overlay(HeaderArtworkProgressOverlay())
                        .clipShape(artworkClipShape)
                }
            }

            if isEditing {
                HStack(spacing: 8) {
                    HeaderArtworkActionButton(
                        icon: "photo.badge.plus",
                        colorScheme: colorScheme,
                        help: NSLocalizedString("header.import_artwork", comment: ""),
                        action: { isImportingArtwork = true }
                    )
                }
                .padding(8)
            }
        }
    }

    private var artworkClipShape: AnyShape {
        header.kind == .artist
            ? AnyShape(Circle())
            : AnyShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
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
            HStack(spacing: 10) {
                HeaderPlayButton(canPlay: canPlay, colorScheme: colorScheme, buttonHeight: buttonHeight, action: onPlay)
                if canEdit {
                    HeaderEditButton(isEditing: isEditing, colorScheme: colorScheme, buttonHeight: buttonHeight,
                                     symbolName: "pencil", action: edit)
                        .help(header.kind == .playlist ? (isEditing ? "保存" : "编辑") : "编辑信息")
                }
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: Self.artworkSide, maxHeight: Self.artworkSide,
               alignment: .leading)
    }

    private var topContent: some View {
        VStack(alignment: .leading, spacing: 5) {
            Group {
                if isEditing {
                    TextField("", text: $editTitle, axis: .vertical)
                        .font(.title.weight(.bold))
                        .textFieldStyle(.plain)
                        .lineLimit(1...2)
                        .onSubmit { commitEdits() }
                } else {
                    Text(header.title)
                        .font(.title)
                        .fontWeight(.bold)
                        .lineLimit(2)
                }
            }
            .foregroundStyle(palette.primaryColor)
            subtitle
            if !header.metadata.isEmpty {
                Text(header.metadata.joined(separator: "   "))
                    .font(.caption)
                    .foregroundStyle(palette.tertiaryColor)
            }
            Spacer().frame(height: 2)
            if isEditing {
                TextField("添加描述…", text: $editDescription, axis: .vertical)
                    .font(.callout)
                    .textFieldStyle(.plain)
                    .foregroundStyle(palette.secondaryColor)
                    .lineLimit(2...5)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if !header.description.isEmpty {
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

    // MARK: Editing

    private var canEdit: Bool {
        guard session != nil else { return false }
        switch selection {
        case .playlist, .album, .artist: return true
        default: return false
        }
    }

    private func edit() {
        switch selection {
        case .artist(let id): infoEditor = .artist(id)
        case .album(let id): infoEditor = .album(id)
        case .playlist:
            if isEditing {
                commitEdits()
            } else {
                editTitle = header.title
                editDescription = header.description
                isEditing = true
            }
        default: break
        }
    }

    private func commitEdits() {
        let title = editTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, case .playlist(let id) = selection, let session else { return }
        isEditing = false
        let description = editDescription
        guard title != header.title || description != header.description else { return }
        let writes = StoreLibraryWrites(session: session, uiState: uiState)
        Task { _ = await writes.updatePlaylist(id, name: title, description: description) }
    }

    private func importArtwork(_ result: Result<[URL], Error>) {
        guard case .playlist(let id) = selection, let session,
              case .success(let urls) = result, let url = urls.first else { return }
        let writes = StoreLibraryWrites(session: session, uiState: uiState)
        isArtworkActionInFlight = true
        Task {
            defer { isArtworkActionInFlight = false }
            let pngData = await Task.detached(priority: .userInitiated) { () -> Data? in
                let didStartAccess = url.startAccessingSecurityScopedResource()
                defer { if didStartAccess { url.stopAccessingSecurityScopedResource() } }
                return HeaderArtworkImport.normalizedPNGData(from: url)
            }.value
            guard let pngData else { return }
            await writes.setPlaylistArtwork(id, pngData: pngData)
        }
    }
}
