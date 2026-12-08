//
//  AllAlbumsView.swift
//  myPlayer2
//
//  Full Albums page reached from Home → Albums → "查看全部".
//  Lives in the main content area; reuses existing albumEntries,
//  deleteAlbum, and ArtworkLoader pipelines.
//
//  Search and sort are driven by the existing top toolbar, not by any
//  page-level controls. Toolbar search writes into
//  `PlaylistPageController.searchText`; toolbar sort writes into
//  `LibraryViewModel.albumSortKey` / `albumSortOrder`. This view simply
//  reads those values to filter and order its rows.
//

import AppKit
import MotionKit
import SwiftUI

// MARK: - Deletion Request

private struct AlbumDeletionRequest: Identifiable {
    let entry: AlbumEntry
    let trackCount: Int
    var id: String { entry.id.uuidString }
}


struct AllAlbumsView: View {
    let pageController: PlaylistPageController

    @Environment(LibraryViewModel.self) private var libraryVM
    @Environment(UIStateViewModel.self) private var uiState
    @Environment(LibraryCacheServices.self) private var cacheServices
    @EnvironmentObject private var themeStore: ThemeStore

    @State private var deletionRequest: AlbumDeletionRequest?
    @State private var editingAlbum: AlbumEntry?
    @State private var toolbarTopInset: CGFloat = 0
    @State private var scrollPositionID: UUID?
    @State private var isUserScrollActive = false
    @State private var pendingUserPosition: UUID?

    var body: some View {
        // Resolve once per ThemeStore tick so AlbumListRow receives plain
        // Color params and doesn't need its own ThemeStore subscription.
        let palette = themeStore.appForegroundPalette
        let primary = palette.primaryColor
        let secondary = palette.secondaryColor
        let tertiary = palette.tertiaryColor
        let albums = filteredAlbums
        let visibleIDs = albums.map(\.id)
        let customSourceIDs = customOrderSourceAlbums.map(\.id)
        return list(
            albums,
            primary: primary,
            secondary: secondary,
            tertiary: tertiary
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear {
            let token = FirstUseHitchDiagnostics.begin(
                "AllAlbumsView.onAppear",
                detail: "albums=\(libraryVM.albumEntries.count), tracks=\(libraryVM.allTracks.count)"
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
            pageController.unregisterCollectionList(selection: .allAlbums)
        }
        .alert(
            NSLocalizedString("sidebar.delete_album_confirm_title", comment: ""),
            isPresented: Binding(
                get: { deletionRequest != nil },
                set: { if !$0 { deletionRequest = nil } }
            ),
            presenting: deletionRequest
        ) { request in
            Button(
                NSLocalizedString("sidebar.delete_album", comment: ""),
                role: .destructive
            ) {
                let entry = request.entry
                deletionRequest = nil
                Task { await libraryVM.deleteAlbum(entry) }
            }
            Button(
                NSLocalizedString("edit.track.cancel", comment: ""),
                role: .cancel
            ) { deletionRequest = nil }
        } message: { request in
            Text(
                String(
                    format: NSLocalizedString("sidebar.delete_album_confirm_message", comment: ""),
                    request.entry.displayTitle,
                    request.trackCount
                )
            )
        }
        .sheet(item: $editingAlbum) { entry in
            AlbumInfoEditSheet(entry: entry) {}
                .presentationSizing(.page)
        }
        .background(
            PlaylistTopChromeInsetReader(topInset: $toolbarTopInset)
                .allowsHitTesting(false)
        )
        .task {
            guard let savedID = pageController.collectionScrollPosition(for: .allAlbums) else { return }
            try? await Task.sleep(for: .milliseconds(40))
            guard !Task.isCancelled else { return }
            scrollPositionID = savedID
        }
    }

    // MARK: List

    private func list(
        _ albums: [AlbumEntry],
        primary: Color,
        secondary: Color,
        tertiary: Color
    ) -> some View {
        GeometryReader { proxy in
            ScrollView(.vertical) {
                ReorderableMultiselectRowsSection(
                    rows: albums,
                    isMultiselectMode: pageController.isMultiselectMode,
                    selectedIDs: pageController.selectedTrackIDs,
                    canReorder: pageController.canManuallyReorderCurrentCollection,
                    isSearchFiltering: isFiltering,
                    coordinateSpaceName: "albumCollectionReorderSpace",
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
                            reason: "manual-album-reorder"
                        )
                    },
                    rowContent: { album, _, _ in
                        AlbumListRow(
                            title: album.displayTitle,
                            artist: album.presentationArtistDisplayName,
                            trackCount: trackCount(for: album),
                            year: album.year,
                            artworkIdentity: album.id.uuidString,
                            loadArtwork: { await loadArtwork(for: album) },
                            titleColor: primary,
                            subtitleColor: secondary,
                            metaColor: tertiary,
                            onOpen: { handleRowTap(album) },
                            onEdit: { editingAlbum = album },
                            onDelete: { requestDelete(album) }
                        )
                        .libraryTrackDropTarget(.album(album.canonicalKey), cornerRadius: 12)
                    },
                    floatingContent: { album in
                        AlbumListRow(
                            title: album.displayTitle,
                            artist: album.presentationArtistDisplayName,
                            trackCount: trackCount(for: album),
                            year: album.year,
                            artworkIdentity: album.id.uuidString,
                            loadArtwork: { await loadArtwork(for: album) },
                            titleColor: primary,
                            subtitleColor: secondary,
                            metaColor: tertiary,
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
                        pageController.updateCollectionScrollPosition(pending, for: .allAlbums)
                    }
                }
            }
        }
    }

    // MARK: Data

    private var filteredAlbums: [AlbumEntry] {
        let token = FirstUseHitchDiagnostics.begin(
            "AllAlbumsView.filteredAlbums",
            detail: "albums=\(libraryVM.albumEntries.count)"
        )
        defer { FirstUseHitchDiagnostics.end(token) }

        let trimmed = normalizedSearchText
        let base: [AlbumEntry]
        if trimmed.isEmpty {
            base = libraryVM.albumEntries
        } else {
            base = libraryVM.albumEntries.filter {
                $0.displayTitle.lowercased().contains(trimmed)
                || $0.primaryArtistDisplayName.lowercased().contains(trimmed)
            }
        }
        return libraryVM.sortedAlbumEntriesForDisplay(base)
    }

    private var customOrderSourceAlbums: [AlbumEntry] {
        libraryVM.sortedAlbumEntriesForDisplay(libraryVM.albumEntries)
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
            selection: .allAlbums,
            visibleItemIDs: visibleIDs,
            customOrderSourceItemIDs: customSourceIDs,
            isFiltering: isFiltering
        )
    }

    private func trackCount(for album: AlbumEntry) -> Int {
        // albumEntries.trackCount is derived at sync time but may be 0 if disk
        // sidecar is fresher than derived stats. Recompute defensively.
        if album.trackCount > 0 { return album.trackCount }
        return libraryVM.allTracks.lazy
            .filter { $0.albumGroupKey == album.canonicalKey }
            .count
    }

    private func open(_ album: AlbumEntry) {
        let targetID = pendingUserPosition ?? album.id
        pageController.updateCollectionScrollPosition(targetID, for: .allAlbums)
        libraryVM.selectedAlbumName = album.displayTitle
        uiState.pushSelectionInHomeContext(
            .album(album.canonicalKey),
            libraryVM: libraryVM
        )
    }

    private func handleRowTap(_ album: AlbumEntry) {
        if LibraryRowInput.selectionModifiersHeld { pageController.updateSelectionModifiers(held: true) }
        if pageController.isMultiselectMode {
            pageController.handleMultiselectItemTap(
                itemID: album.id,
                extendingRange: LibraryRowInput.isShiftPressed
            )
        } else {
            open(album)
        }
    }

    private func requestDelete(_ album: AlbumEntry) {
        deletionRequest = AlbumDeletionRequest(
            entry: album,
            trackCount: trackCount(for: album)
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

extension AllAlbumsView {
    /// The album's own cover, else its first track's.
    fileprivate func loadArtwork(for album: AlbumEntry) async -> NSImage? {
        let side = AlbumListRow.artworkPixelSide
        let targetSize = CGSize(width: side, height: side)
        if let data = album.artworkData, !data.isEmpty {
            let checksum = ArtworkLoader.checksum(for: data)
            let key = ArtworkLoader.cacheKey(
                trackID: album.id,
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
        if let artworkFileURL = album.artworkFileURL,
           let loaded = await ArtworkLoader.loadImage(
               fileURL: artworkFileURL,
               cacheKey: ArtworkLoader.fileCacheKey(
                   fileURL: artworkFileURL,
                   targetPixelSize: targetSize
               ),
               targetPixelSize: targetSize,
               derivativeStore: cacheServices.artworkDerivativeStore
           )
        {
            return loaded
        }
        let key = album.canonicalKey
        guard let firstTrack = libraryVM.allTracks.first(where: { $0.albumGroupKey == key }) else { return nil }
        if let artworkFileURL = firstTrack.existingArtworkURL() {
            let cacheKey = ArtworkLoader.fileCacheKey(
                fileURL: artworkFileURL,
                targetPixelSize: targetSize
            )
            return await ArtworkLoader.loadImage(
                fileURL: artworkFileURL,
                cacheKey: cacheKey,
                targetPixelSize: targetSize,
                derivativeStore: cacheServices.artworkDerivativeStore
            )
        }
        guard let data = await firstTrack.loadArtworkDataOffMainIfNeeded(), !data.isEmpty else { return nil }
        let checksum = ArtworkLoader.checksum(for: data)
        let cacheKey = ArtworkLoader.cacheKey(
            trackID: album.id,
            checksum: checksum,
            targetPixelSize: targetSize
        )
        return await ArtworkLoader.loadImage(
            artworkData: data,
            cacheKey: cacheKey,
            targetPixelSize: targetSize,
            derivativeStore: cacheServices.artworkDerivativeStore
        )
    }
}
