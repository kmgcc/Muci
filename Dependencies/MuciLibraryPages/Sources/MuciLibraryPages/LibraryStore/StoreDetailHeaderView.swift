//
//  StoreDetailHeaderView.swift
//  kmgccc_player
//
//  The header of a playlist, album or artist page: cover, title, the album's
//  artist (opens their page), metadata, the description (opens the
//  reader), the play button and the edit button. v1's layout and type:
//  a playlist edits its name, description, cover and the folders it
//  follows in place; an album
//  or artist opens its information editor.
//

import MotionKit
import MuciBackgroundWork
import MuciColor
import MuciFoundation
import MuciInterface
import MuciLibraryStore
import MuciModels
import MuciPlayer
import MuciSkins
import MuciTheme
import SwiftUI
import UniformTypeIdentifiers

struct StoreDetailHeaderView: View {
    let header: StoreDetailHeader
    let appearance: DetailHeaderAppearance
    let canPlay: Bool
    let onPlay: () -> Void
    let onOpenArtist: ([ArtistCredit]) -> Void
    /// The page the header heads; nil leaves it read-only.
    var selection: BrowseSelection?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    @Environment(LibraryCacheServices.self) private var cacheServices: LibraryCacheServices?
    @Environment(\.storeLibrarySession) private var session
    @Environment(UIStateViewModel.self) private var uiState: UIStateViewModel?
    @Environment(\.motionTokens) private var motionTokens
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var themeStore: ThemeStore

    @State private var isShowingDescriptionReader = false
    @State private var isEditing = false
    @State private var downloadOffer = LibraryDownloads.Offer()
    @Environment(\.libraryTrackActions) private var trackActions

    private struct DownloadKey: Equatable {
        let selection: BrowseSelection?
        let downloads: ServerDownloads?
        /// Changes with the number of songs.
        let hasTracks: [String]
    }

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

    private struct CoverKey: Hashable {
        let identity: String?
        let pixelSide: Int
    }

    private struct ColorKey: Hashable {
        let identity: String?
        let isDark: Bool
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 20) {
            artworkView
                .frame(width: Self.artworkSide, height: Self.artworkSide)
                .background(HeaderArtworkBoundsReporter { appearance.halo.updateAnchor(bounds: $0) })
            textColumn
                .transaction { $0.animation = nil }
        }
        .padding(.horizontal, Constants.Layout.listHorizontalPadding + Constants.Layout.TrackRow.horizontalPadding)
        .padding(.vertical, 20)
        .task(id: CoverKey(identity: artworkSource.identity, pixelSide: pixelSide)) { await loadArtwork() }
        .task(id: ColorKey(identity: artworkSource.identity, isDark: colorScheme == .dark)) { await loadColors() }
        .onChange(of: header.artwork == nil && header.hasTracks, initial: true) { requestMissingArtwork() }
        .task(id: DownloadKey(selection: selection, downloads: trackActions.downloads?.state, hasTracks: header.metadata)) {
            guard let selection, let downloads = trackActions.downloads else { return downloadOffer = .init() }
            let offer = await downloads.pageOffer(selection)
            if !Task.isCancelled { downloadOffer = offer }
        }
        .environment(\.libraryPresentedAccentColor, appearance.accent ?? themeStore.accentColor)
        .environment(\.libraryHeaderSemanticPalette, appearance.palette)
        .environment(\.libraryHeaderForegroundPalette, appearance.foreground)
        .sheet(isPresented: $isShowingDescriptionReader) {
            DetailDescriptionReaderSheet(
                title: header.readerTitle,
                systemImage: header.readerSystemImage,
                subtitle: header.readerSubtitle,
                text: header.description,
                artworkImage: appearance.incomingCover ?? appearance.cover,
                isCircleArtwork: header.kind == .artist,
                paletteOverride: appearance.foreground,
                accentColorOverride: appearance.palette.map {
                    colorScheme == .dark ? $0.uiAccentOnDarkColor : $0.uiAccentOnLightColor
                }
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
                // An album with motion artwork loops it over the cover.
                MotionArtworkView(
                    resource: header.motion.map { MotionArtworkResource($0) }, isPlaying: true, followsSong: false
                ) {
                    coverImage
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
                    if header.hasTracks {
                        HeaderArtworkActionButton(
                            icon: "wand.and.stars",
                            colorScheme: colorScheme,
                            help: NSLocalizedString("header.generate_artwork", comment: ""),
                            action: drawArtwork
                        )
                    }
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

    private var coverImage: some View {
        ZStack {
            if let cover = appearance.cover {
                Image(nsImage: cover)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                ArtworkPlaceholderView.header(size: Self.artworkSide, isCircle: header.kind == .artist)
            }
            if let incoming = appearance.incomingCover {
                Image(nsImage: incoming)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .opacity(appearance.incomingOpacity)
            }
        }
    }

    private var artworkClipShape: AnyShape {
        header.kind == .artist
            ? AnyShape(Circle())
            : AnyShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var pixelSide: Int { Int((Self.artworkSide * displayScale).rounded(.up)) }

    private var artworkSource: DetailHeaderAppearance.Source {
        let drawsName = header.kind == .artist && header.artwork == nil
        let file = drawsName ? header.placeholderArtwork : header.artwork
        return .init(file: file.map { .init(hash: $0.hash, url: $0.url) }, drawnName: drawsName ? header.title : nil)
    }

    private func loadArtwork() async {
        guard let cacheServices else { return }
        await appearance.loadCover(
            artworkSource, pixelSide: pixelSide, derivatives: cacheServices.artworkDerivativeStore,
            motion: .init(tokens: motionTokens, policy: motionPolicy.resolving(accessibilityReduceMotion: reduceMotion)))
    }

    private func loadColors() async {
        guard let cacheServices else { return }
        await appearance.loadColors(artworkSource, isDark: colorScheme == .dark, extractor: cacheServices.headerColorExtractor)
    }

    /// The library has no cover yet: artists are looked up once, a
    /// playlist has one drawn from its songs.
    private func requestMissingArtwork() {
        guard header.artwork == nil, let work = session?.work else { return }
        switch selection {
        case .artist(let id): Task { await work.enrichment.lookUpArtist(id) }
        case .playlist(let id) where header.hasTracks: work.artwork.covers.request([id], priority: .userRequested)
        default: break
        }
    }

    // MARK: Text

    private var palette: AppForegroundPalette { appearance.foreground ?? themeStore.appForegroundPalette }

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
                downloadButton
                if case .playlist(let id) = selection, let session, session.capabilities.followsFolders, header.server == nil {
                    PlaylistSourceButton(session: session, playlistID: id, playlistName: header.title, isEditing: isEditing, buttonHeight: buttonHeight)
                        .id(id)
                }
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: Self.artworkSide, maxHeight: Self.artworkSide,
               alignment: .leading)
    }

    /// Asks for the page's songs, then shows them arrive, then that they are here.
    @ViewBuilder
    private var downloadButton: some View {
        if let downloads = trackActions.downloads, let selection {
            if !downloadOffer.waiting.isEmpty {
                let total = downloadOffer.remove.count, done = total - downloadOffer.waiting.count
                let service = downloads.session?.downloads
                let arriving = service?.arriving.map { downloadOffer.waiting.contains($0.trackID) } == true ? service?.arrivingFraction ?? 0 : 0
                HeaderDownloadProgress(fraction: (Double(done) + arriving) / Double(total), colorScheme: colorScheme, buttonHeight: buttonHeight)
                    .help("正在下载，已完成 \(done) / \(total) 首")
                    .accessibilityElement()
                    .accessibilityLabel("正在下载，已完成 \(done) / \(total) 首")
            } else if !downloadOffer.download.isEmpty, !downloadOffer.isFollowed {
                HeaderEditButton(isEditing: false, colorScheme: colorScheme, buttonHeight: buttonHeight, symbolName: "arrow.down") {
                    let asked = downloadOffer
                    // At once; the list of downloads follows a moment later.
                    downloadOffer.waiting = asked.download
                    downloadOffer.remove = Array(Set(asked.remove).union(asked.download))
                    let request = downloads.download(.page(selection), asked)
                    Task { if await !request.value { downloadOffer = asked } }
                }
                .help("下载")
                .accessibilityLabel("下载")
            } else if !downloadOffer.remove.isEmpty, !downloadOffer.isFollowed {
                HeaderDownloadedMark(colorScheme: colorScheme, buttonHeight: buttonHeight)
            }
        }
    }

    private var topContent: some View {
        VStack(alignment: .leading, spacing: 5) {
            Group {
                if isEditing {
                    TextHuggingField(text: $editTitle, lines: 1...2)
                        .font(.title.weight(.bold))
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
                TextHuggingField(placeholder: "添加描述…", text: $editDescription, lines: 2...5, takesNewlines: true)
                    .font(.callout)
                    .foregroundStyle(palette.secondaryColor)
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
        if !header.subtitleArtists.isEmpty {
            Button { onOpenArtist(header.subtitleArtists) } label: { text }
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
        case .playlist: return header.server?.isEditable != false
        case .album, .artist: return true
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

    private func drawArtwork() {
        guard case .playlist(let id) = selection, let session, !isArtworkActionInFlight else { return }
        isArtworkActionInFlight = true
        Task {
            defer { isArtworkActionInFlight = false }
            do {
                try await StoreDerivedArtwork.drawCover(of: id, in: session, variation: Int.random(in: 0...Int.max))
            } catch {
                Log.error("[StoreDetailHeader] cover not drawn: \(error)", category: .library)
            }
        }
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

/// Where the cover is on the page: the halo follows it sideways; its
/// vertical place comes from the scroll offset.
private struct HeaderArtworkBoundsReporter: View {
    let onChange: (CGRect) -> Void

    var body: some View {
        GeometryReader { geo in
            let frame = geo.frame(in: .named(DetailScrollSpace.name))
            Color.clear
                .onAppear { onChange(frame) }
                .onChange(of: frame.midX) { onChange(frame) }
        }
    }
}

/// The scroll viewport of a detail page.
enum DetailScrollSpace {
    static let name = "detailScroll"
}

/// Reports a detail page's scroll offset at most 20 times a second.
struct DetailScrollOffsetSensor: View {
    let onChange: (CGFloat) -> Void
    @State private var lastReportedOffset: CGFloat?
    @State private var lastReportUptime: TimeInterval = 0

    private let reportEpsilon: CGFloat = 18.0
    private let minReportInterval: TimeInterval = 1.0 / 20.0

    var body: some View {
        GeometryReader { geo in
            let offset = geo.frame(in: .named(DetailScrollSpace.name)).minY
            Color.clear
                .onAppear { report(offset) }
                .onChange(of: offset) { _, newOffset in report(newOffset) }
        }
    }

    private func report(_ offset: CGFloat) {
        if let lastReportedOffset, abs(offset - lastReportedOffset) < reportEpsilon { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastReportUptime >= minReportInterval else { return }
        lastReportedOffset = offset
        lastReportUptime = now
        onChange(offset)
    }
}

/// A plain field as wide as its text: the space beside it is blank space,
/// where a click ends editing.
private struct TextHuggingField: View {
    var placeholder = ""
    @Binding var text: String
    let lines: ClosedRange<Int>
    /// Return starts a new line; a text field would submit and select
    /// everything, and the next line would replace it.
    var takesNewlines = false

    var body: some View {
        // A last line without text has no height of its own.
        Text(text.isEmpty ? (placeholder.isEmpty ? " " : placeholder) : text.hasSuffix("\n") ? text + " " : text)
            .lineLimit(lines)
            // Room for the insertion point, and never narrower than the field's own wrapping.
            .padding(.trailing, 8)
            .hidden()
            .overlay(alignment: .topLeading) {
                if takesNewlines { editor } else {
                    TextField(placeholder, text: $text, axis: .vertical)
                        .textFieldStyle(.plain)
                        .lineLimit(lines)
                }
            }
    }

    private var editor: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: $text)
                .scrollContentBackground(.hidden)
                .scrollIndicators(.never)
                .scrollBounceBehavior(.basedOnSize)
                // The text view's own margin beside its lines.
                .padding(.horizontal, -5)
            if text.isEmpty {
                Text(placeholder)
                    .foregroundStyle(.tertiary)
                    .allowsHitTesting(false)
            }
        }
    }
}
