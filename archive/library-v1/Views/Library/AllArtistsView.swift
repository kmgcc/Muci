//
//  AllArtistsView.swift
//  myPlayer2
//
//  Full Artists page reached from Home → Artists → "查看全部".
//  Lives in the main content area; reuses existing artistEntries,
//  deleteArtist, and ArtistArtworkGenerator pipelines.
//
//  Search and sort are driven by the existing top toolbar, not by any
//  page-level controls. Toolbar search writes into
//  `PlaylistPageController.searchText`; toolbar sort writes into
//  `LibraryViewModel.artistSortKey` / `artistSortOrder`. This view simply
//  reads those values to filter and order its rows.
//

import AppKit
import MotionKit
import SwiftUI

// MARK: - Deletion Request

private struct ArtistDeletionRequest: Identifiable {
    let entry: ArtistEntry
    let trackCount: Int
    var id: String { entry.id.uuidString }
}


struct AllArtistsView: View {
    let pageController: PlaylistPageController

    @Environment(LibraryViewModel.self) private var libraryVM
    @Environment(UIStateViewModel.self) private var uiState
    @Environment(LibraryCacheServices.self) private var cacheServices
    @EnvironmentObject private var themeStore: ThemeStore

    @State private var deletionRequest: ArtistDeletionRequest?
    @State private var editingArtist: ArtistEntry?
    @State private var toolbarTopInset: CGFloat = 0
    @State private var scrollPositionID: UUID?
    @State private var isUserScrollActive = false
    @State private var pendingUserPosition: UUID?

    var body: some View {
        // Single ThemeStore subscription; rows get plain Color params.
        let palette = themeStore.appForegroundPalette
        let primary = palette.primaryColor
        let secondary = palette.secondaryColor
        let artists = filteredArtists
        let visibleIDs = artists.map(\.id)
        let customSourceIDs = customOrderSourceArtists.map(\.id)
        return list(
            artists,
            primary: primary,
            secondary: secondary
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear {
            let token = FirstUseHitchDiagnostics.begin(
                "AllArtistsView.onAppear",
                detail: "artists=\(libraryVM.artistEntries.count), tracks=\(libraryVM.allTracks.count)"
            )
            FirstUseHitchDiagnostics.end(token)
            pageController.bindCollectionList(libraryVM: libraryVM, uiState: uiState)
            registerCollectionList(
                visibleIDs: visibleIDs,
                customSourceIDs: customSourceIDs,
                isFiltering: isFiltering
            )
        }
        .onChange(of: visibleIDs) { _, newIDs in
            registerCollectionList(
                visibleIDs: newIDs,
                customSourceIDs: customSourceIDs,
                isFiltering: isFiltering
            )
        }
        .onChange(of: customSourceIDs) { _, newIDs in
            registerCollectionList(
                visibleIDs: visibleIDs,
                customSourceIDs: newIDs,
                isFiltering: isFiltering
            )
        }
        .onChange(of: isFiltering) { _, newValue in
            registerCollectionList(
                visibleIDs: visibleIDs,
                customSourceIDs: customSourceIDs,
                isFiltering: newValue
            )
        }
        .onDisappear {
            pageController.unregisterCollectionList(selection: .allArtists)
        }
        .alert(
            NSLocalizedString("sidebar.delete_artist_confirm_title", comment: ""),
            isPresented: Binding(
                get: { deletionRequest != nil },
                set: { if !$0 { deletionRequest = nil } }
            ),
            presenting: deletionRequest
        ) { request in
            Button(
                NSLocalizedString("sidebar.delete_artist", comment: ""),
                role: .destructive
            ) {
                let entry = request.entry
                deletionRequest = nil
                Task { await libraryVM.deleteArtist(entry) }
            }
            Button(
                NSLocalizedString("edit.track.cancel", comment: ""),
                role: .cancel
            ) { deletionRequest = nil }
        } message: { request in
            Text(
                String(
                    format: NSLocalizedString("sidebar.delete_artist_confirm_message", comment: ""),
                    request.entry.displayName,
                    request.trackCount
                )
            )
        }
        .sheet(item: $editingArtist) { entry in
            ArtistInfoEditSheet(entry: entry) {}
                .presentationSizing(.page)
        }
        .background(
            PlaylistTopChromeInsetReader(topInset: $toolbarTopInset)
                .allowsHitTesting(false)
        )
        .task {
            guard let savedID = pageController.collectionScrollPosition(for: .allArtists) else { return }
            try? await Task.sleep(for: .milliseconds(40))
            guard !Task.isCancelled else { return }
            scrollPositionID = savedID
        }
    }

    // MARK: List

    private func list(
        _ artists: [ArtistEntry],
        primary: Color,
        secondary: Color
    ) -> some View {
        GeometryReader { proxy in
            ScrollView(.vertical) {
                ReorderableMultiselectRowsSection(
                    rows: artists,
                    isMultiselectMode: pageController.isMultiselectMode,
                    selectedIDs: pageController.selectedTrackIDs,
                    canReorder: pageController.canManuallyReorderCurrentCollection,
                    isSearchFiltering: isFiltering,
                    coordinateSpaceName: "artistCollectionReorderSpace",
                    rowCornerRadius: 12,
                    bottomSpacerHeight: 120,
                    badgeText: { "\($0)" },
                    rowHeight: { _ in 76 },
                    onClearSelection: {
                        pageController.clearMultiselectState()
                    },
                    onBeginReorder: {
                        pageController.beginManualTrackReorderInteraction()
                    },
                    onEndReorder: {
                        pageController.endManualTrackReorderInteraction()
                    },
                    onCommitOrder: { orderedIDs in
                        pageController.commitManualCollectionOrder(
                            orderedItemIDs: orderedIDs,
                            reason: "manual-artist-reorder"
                        )
                    },
                    rowContent: { artist, _, _ in
                        ArtistListRow(
                            name: artist.displayName,
                            trackCount: trackCount(for: artist),
                            albumCount: albumCount(for: artist),
                            artworkIdentity: artworkIdentity(for: artist),
                            loadArtwork: { await loadArtwork(for: artist) },
                            titleColor: primary,
                            subtitleColor: secondary,
                            onOpen: { handleRowTap(artist) },
                            onEdit: { editingArtist = artist },
                            onDelete: { requestDelete(artist) }
                        )
                        .libraryTrackDropTarget(.artist(artist.canonicalName), cornerRadius: 12)
                    },
                    floatingContent: { artist in
                        ArtistListRow(
                            name: artist.displayName,
                            trackCount: trackCount(for: artist),
                            albumCount: albumCount(for: artist),
                            artworkIdentity: artworkIdentity(for: artist),
                            loadArtwork: { await loadArtwork(for: artist) },
                            titleColor: primary,
                            subtitleColor: secondary,
                            enableSecondaryInteractions: false,
                            onOpen: {},
                            onEdit: {},
                            onDelete: {}
                        )
                    }
                )
                .padding(.horizontal, Constants.Layout.listHorizontalPadding)
                .padding(.top, 16 + toolbarTopInset)
            }
            .frame(width: proxy.size.width, height: proxy.size.height + toolbarTopInset, alignment: .topLeading)
            .modifier(
                ScrollEdgeFadeTrackingMask(
                    topFadeHeight: 32,
                    bottomFadeHeight: 32,
                    topChromeInset: toolbarTopInset
                )
            )
            .offset(y: -toolbarTopInset)
            .scrollPosition(
                id: Binding<UUID?>(
                    get: {
                        guard !isUserScrollActive else { return nil }
                        return scrollPositionID
                    },
                    set: { newValue in
                        if isUserScrollActive {
                            pendingUserPosition = newValue
                        }
                    }
                ),
                anchor: .top
            )
            .onScrollPhaseChange { oldPhase, newPhase in
                let wasUserActive = oldPhase == .tracking || oldPhase == .interacting || oldPhase == .decelerating
                let isUserActive = newPhase == .tracking || newPhase == .interacting || newPhase == .decelerating
                self.isUserScrollActive = isUserActive
                if isUserActive {
                    scrollPositionID = nil
                }
                if newPhase == .idle && wasUserActive {
                    if let pending = pendingUserPosition {
                        pageController.updateCollectionScrollPosition(pending, for: .allArtists)
                    }
                }
            }
        }
    }

    // MARK: Data

    private var filteredArtists: [ArtistEntry] {
        let token = FirstUseHitchDiagnostics.begin(
            "AllArtistsView.filteredArtists",
            detail: "artists=\(libraryVM.artistEntries.count)"
        )
        defer { FirstUseHitchDiagnostics.end(token) }

        let trimmed = normalizedSearchText
        let base: [ArtistEntry]
        if trimmed.isEmpty {
            base = libraryVM.artistEntries
        } else {
            base = libraryVM.artistEntries.filter {
                $0.displayName.lowercased().contains(trimmed)
            }
        }
        return libraryVM.sortedArtistEntriesForDisplay(base)
    }

    private var customOrderSourceArtists: [ArtistEntry] {
        libraryVM.sortedArtistEntriesForDisplay(libraryVM.artistEntries)
    }

    private var normalizedSearchText: String {
        pageController.searchText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private var isFiltering: Bool {
        !normalizedSearchText.isEmpty
    }

    private func registerCollectionList(
        visibleIDs: [UUID],
        customSourceIDs: [UUID],
        isFiltering: Bool
    ) {
        pageController.registerCollectionList(
            selection: .allArtists,
            visibleItemIDs: visibleIDs,
            customOrderSourceItemIDs: customSourceIDs,
            isFiltering: isFiltering
        )
    }

    private func trackCount(for artist: ArtistEntry) -> Int {
        if artist.trackCount > 0 { return artist.trackCount }
        let canonical = artist.canonicalName
        return libraryVM.allTracks.lazy
            .filter { LibraryNormalization.containsArtist(canonical, in: $0) }
            .count
    }

    private func albumCount(for artist: ArtistEntry) -> Int {
        if artist.albumCount > 0 { return artist.albumCount }
        let canonical = artist.canonicalName
        let albums = libraryVM.allTracks.lazy
            .filter { LibraryNormalization.containsArtist(canonical, in: $0) }
            .compactMap { $0.albumGroupKey }
        return Set(albums).count
    }

    private func open(_ artist: ArtistEntry) {
        let targetID = pendingUserPosition ?? artist.id
        pageController.updateCollectionScrollPosition(targetID, for: .allArtists)
        uiState.pushSelectionInHomeContext(
            .artist(artist.canonicalName),
            libraryVM: libraryVM
        )
    }

    private func handleRowTap(_ artist: ArtistEntry) {
        if LibraryRowInput.selectionModifiersHeld { pageController.updateSelectionModifiers(held: true) }
        if pageController.isMultiselectMode {
            pageController.handleMultiselectItemTap(
                itemID: artist.id,
                extendingRange: LibraryRowInput.isShiftPressed
            )
        } else {
            open(artist)
        }
    }

    private func requestDelete(_ artist: ArtistEntry) {
        deletionRequest = ArtistDeletionRequest(
            entry: artist,
            trackCount: trackCount(for: artist)
        )
    }

    private func compareInt(_ a: Int, _ b: Int) -> ComparisonResult {
        a == b ? .orderedSame : (a < b ? .orderedAscending : .orderedDescending)
    }
    private func compareDouble(_ a: Double, _ b: Double) -> ComparisonResult {
        a == b ? .orderedSame : (a < b ? .orderedAscending : .orderedDescending)
    }
    private func compareDate(_ a: Date, _ b: Date) -> ComparisonResult {
        a == b ? .orderedSame : (a < b ? .orderedAscending : .orderedDescending)
    }

    private func compareAggregateMetric(
        _ lhs: LibraryAggregateStats.Metric,
        _ rhs: LibraryAggregateStats.Metric
    ) -> ComparisonResult {
        if lhs.hasData != rhs.hasData {
            return lhs.hasData ? .orderedDescending : .orderedAscending
        }
        return compareDouble(lhs.value, rhs.value)
    }
}

// MARK: - Row artwork

extension AllArtistsView {
    /// Changes when the stored cover does.
    fileprivate func artworkIdentity(for artist: ArtistEntry) -> String {
        [
            artist.id.uuidString,
            String(artist.updatedAt.timeIntervalSince1970),
            artist.artworkFileName ?? "",
            String(artist.artworkData?.count ?? 0),
        ].joined(separator: ":")
    }

    /// The stored cover, else one fetched online, else one drawn from the
    /// artist's track covers.
    fileprivate func loadArtwork(for artist: ArtistEntry) async -> NSImage? {
        let current = libraryVM.artistEntries.first(where: { $0.id == artist.id }) ?? artist
        if let image = await loadPersistedArtwork(from: current) {
            return image
        }

        let didAutofill = await libraryVM.autofillArtistArtworkIfMissing(current)
        guard !Task.isCancelled else { return nil }
        if didAutofill,
           let refreshed = libraryVM.artistEntries.first(where: { $0.id == artist.id }),
           let image = await loadPersistedArtwork(from: refreshed)
        {
            return image
        }

        let canonical = artist.canonicalName
        let tracks = libraryVM.allTracks.filter {
            LibraryNormalization.containsArtist(canonical, in: $0)
        }
        let trackSources = tracks.map { $0.artistArtworkSource() }
        return await ArtistArtworkGenerator.shared.generateArtwork(
            artistName: artist.displayName,
            trackSources: trackSources
        )
    }

    private func loadPersistedArtwork(from entry: ArtistEntry) async -> NSImage? {
        let side = ArtistListRow.artworkPixelSide
        let targetSize = CGSize(width: side, height: side)
        if let data = entry.artworkData, !data.isEmpty {
            let checksum = ArtworkLoader.checksum(for: data)
            let key = ArtworkLoader.cacheKey(
                trackID: entry.id,
                checksum: checksum,
                targetPixelSize: targetSize
            )
            return await ArtworkLoader.loadImage(
                artworkData: data,
                cacheKey: key,
                targetPixelSize: targetSize,
                derivativeStore: cacheServices.artworkDerivativeStore
            )
        }
        guard let artworkFileURL = entry.artworkFileURL else { return nil }
        let key = ArtworkLoader.fileCacheKey(
            fileURL: artworkFileURL,
            targetPixelSize: targetSize
        )
        return await ArtworkLoader.loadImage(
            fileURL: artworkFileURL,
            cacheKey: key,
            targetPixelSize: targetSize,
            derivativeStore: cacheServices.artworkDerivativeStore
        )
    }
}
