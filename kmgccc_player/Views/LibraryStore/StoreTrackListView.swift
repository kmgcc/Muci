//
//  StoreTrackListView.swift
//  kmgccc_player
//
//  A v2 library's track list page: All Songs, and playlist, album and
//  artist pages with their header on top. The rows are the
//  library's shared row view in the shared AppKit table; only the visible
//  ones are read.
//

import MotionKit
import MuciLibraryStore
import SwiftUI

struct StoreTrackListView: View {
    let session: StoreLibrarySession
    let browse: LibraryBrowseModel
    let selection: BrowseSelection

    @State private var page: StoreTrackListPage?
    @State private var header = LiveQueryModel<StoreDetailHeader?>()
    @State private var scrollFadeTopChromeInset: CGFloat = 0
    @State private var scrollPosition = ScrollPosition()
    @State private var rowsTop: CGFloat = 0

    private struct PageKey: Hashable {
        let generation: UInt64
        let selection: BrowseSelection
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(
                PlaylistTopChromeInsetReader(topInset: $scrollFadeTopChromeInset)
                    .allowsHitTesting(false)
            )
            .frame(minWidth: 320)
            .task(id: PageKey(generation: session.generation, selection: selection)) {
                page?.stop()
                let page = StoreTrackListPage(session: session, selection: selection, playback: .session(session))
                self.page = page
                page?.show(order: browse.trackOrder)
                if let page { browse.setActiveTrackPage(page) }
                if hasHeader {
                    header.start(session: session, selection: selection)
                } else {
                    header.stop()
                }
            }
            .onChange(of: browse.trackOrder) { _, order in
                page?.show(order: order)
            }
            .onDisappear {
                if let page { browse.clearActiveTrackPage(page) }
                page?.stop()
                page = nil
                header.stop()
            }
    }

    private var hasHeader: Bool {
        switch selection {
        case .playlist, .album, .artist: true
        default: false
        }
    }

    @ViewBuilder
    private var content: some View {
        if let page, let failure = page.failure {
            LibraryLoadFailedView(message: failure) {
                page.list.ids.refresh()
                page.summary.refresh()
            }
        } else if let page, let ids = page.ids {
            if ids.isEmpty, !hasHeader {
                LibraryNoSongsView()
            } else {
                trackList(page: page, ids: ids)
            }
        } else {
            PlaylistDetailSkeletonView(showHeader: hasHeader)
        }
    }

    private func trackList(page: StoreTrackListPage, ids: [String]) -> some View {
        GeometryReader { proxy in
            ScrollView(.vertical) {
                VStack(spacing: 0) {
                    if let value = header.value ?? nil {
                        StoreDetailHeaderView(
                            header: value,
                            canPlay: (page.summary.value?.count ?? 0) > 0,
                            onPlay: { playAll(page) },
                            onOpenArtist: { browse.push(.artist($0)) }
                        )
                        Spacer().frame(height: 12)
                    }
                    StoreTrackRows(page: page, ids: ids)
                        .padding(.horizontal, Constants.Layout.listHorizontalPadding)
                        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(Self.contentSpace)).minY } action: {
                            rowsTop = $0
                        }
                }
                .padding(.top, contentTopPadding + scrollFadeTopChromeInset)
                .padding(.bottom, listBottomPadding)
                .transaction { $0.animation = nil }
                .coordinateSpace(name: Self.contentSpace)
            }
            .scrollPosition($scrollPosition)
            .onChange(of: browse.revealRequest, initial: true) { _, request in
                reveal(request, ids: ids, viewport: proxy.size.height)
            }
            .frame(width: proxy.size.width, height: proxy.size.height + scrollFadeTopChromeInset, alignment: .topLeading)
            .modifier(
                ScrollEdgeFadeTrackingMask(
                    topFadeHeight: fadeHeight,
                    bottomFadeHeight: fadeHeight,
                    topChromeInset: scrollFadeTopChromeInset
                )
            )
            .offset(y: -scrollFadeTopChromeInset)
        }
        .id(PageKey(generation: session.generation, selection: selection))
    }

    private static let contentSpace = "StoreTrackListContent"

    /// Centres the requested song in the viewport.
    private func reveal(_ request: LibraryBrowseModel.RevealRequest?, ids: [String], viewport: CGFloat) {
        guard let request, request.selection == selection else { return }
        browse.finishReveal(request)
        guard let index = ids.firstIndex(of: request.trackID) else { return }
        let rowHeight = Constants.Layout.TrackRow.height
        let y = rowsTop + CGFloat(index) * rowHeight - (viewport - rowHeight) / 2
        withAnimation(.smooth) { scrollPosition.scrollTo(y: max(0, y)) }
    }

    private func playAll(_ page: StoreTrackListPage) {
        Task {
            do {
                try await page.playAll()
            } catch {
                Log.error("[StoreTrackList] play all failed: \(error)", category: .audio)
            }
        }
    }

    private var contentTopPadding: CGFloat { 16 }
    private var listBottomPadding: CGFloat { 16 }
    private var fadeHeight: CGFloat { 32 }
}

/// What makes the table reload: another list or a new ID list.
private struct StoreTrackRowsData: Equatable {
    let selection: BrowseSelection
    let order: TrackOrder?
    let seq: Int64
    let count: Int
}

/// What makes visible rows rebuild in place.
private struct StoreTrackRowsPresentation: Equatable {
    let rowsRevision: Int
    /// Album pages: the catalog numbers arrived or changed.
    let trackNumbersSeq: Int64
    let currentTrackID: UUID?
    let colorScheme: ColorScheme
    let accentColor: Color
    let primaryColor: Color
    let secondaryColor: Color
    let tertiaryColor: Color
    let artworkTintMode: AppSettings.ArtworkTintMode
}

private struct StoreTrackRows: View {
    let page: StoreTrackListPage
    let ids: [String]

    @Environment(\.storeLibrarySession) private var session
    @Environment(PlayerViewModel.self) private var playerVM
    @Environment(AppSettings.self) private var settings
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.motionTokens) private var motionTokens
    @Environment(\.motionPolicy) private var motionPolicy

    private let rowHeight = Constants.Layout.TrackRow.height
    private let bottomSpacerHeight: CGFloat = 160

    var body: some View {
        let palette = themeStore.appForegroundPalette
        let presentation = StoreTrackRowsPresentation(
            rowsRevision: page.list.rowsRevision,
            trackNumbersSeq: page.trackNumbers?.seq ?? -1,
            currentTrackID: playerVM.currentTrack?.id,
            colorScheme: themeStore.colorScheme,
            accentColor: themeStore.accentColor,
            primaryColor: palette.primaryColor,
            secondaryColor: palette.secondaryColor,
            tertiaryColor: palette.tertiaryColor,
            artworkTintMode: settings.artworkTintMode
        )
        TrackRowsTable(
            rowCount: ids.count,
            dataRevision: StoreTrackRowsData(selection: page.selection, order: page.order,
                                             seq: page.list.ids.seq, count: ids.count),
            presentation: presentation,
            holdsUpdates: false,
            rowID: { AnyHashable(ids[$0]) },
            rowHeight: { _ in rowHeight },
            rowContent: { index in
                row(ids[index], at: index, presentation: presentation)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: rowHeight, alignment: .leading)
            },
            onRowPrepared: { page.prepareRows(around: $0) }
        )
        .frame(maxWidth: .infinity)
        .frame(height: CGFloat(ids.count) * rowHeight + bottomSpacerHeight, alignment: .top)
    }

    @ViewBuilder
    private func row(_ id: String, at index: Int, presentation: StoreTrackRowsPresentation) -> some View {
        Group {
            if let model = page.row(id) {
                TrackRowView(
                    model: model,
                    isPlaying: presentation.currentTrackID == model.id,
                    leadingIndexText: page.leadingIndexText(for: id, at: index),
                    showsArtwork: page.showsArtwork,
                    onTap: { _ in play(from: id) },
                    rowPrimaryColor: presentation.primaryColor,
                    rowSecondaryColor: presentation.secondaryColor,
                    rowTertiaryColor: presentation.tertiaryColor,
                    artworkTintMode: presentation.artworkTintMode,
                    rowColorScheme: presentation.colorScheme
                ) {
                    EmptyView()
                }
                .equatable()
            } else {
                Color.clear
            }
        }
        // Each cell is its own hosting root.
        .modifier(StoreHostedRowEnvironment(session: session, presentation: presentation,
                                            motionTokens: motionTokens, motionPolicy: motionPolicy))
    }

    private func play(from id: String) {
        Task {
            do {
                try await page.play(from: id)
            } catch {
                Log.error("[StoreTrackList] play failed: \(error)", category: .audio)
            }
        }
    }
}

private struct StoreHostedRowEnvironment: ViewModifier {
    let session: StoreLibrarySession?
    let presentation: StoreTrackRowsPresentation
    let motionTokens: MotionTokens
    let motionPolicy: MotionPolicy

    func body(content: Content) -> some View {
        Group {
            if let session {
                content.storeLibraryEnvironment(session)
            } else {
                content
            }
        }
        .environment(\.libraryPresentedAccentColor, presentation.accentColor)
        .tint(presentation.accentColor)
        .accentColor(presentation.accentColor)
        .environment(\.colorScheme, presentation.colorScheme)
        .environment(\.motionTokens, motionTokens)
        .environment(\.motionPolicy, motionPolicy)
    }
}
