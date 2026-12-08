//
//  AllPlaylistsView.swift
//  myPlayer2
//
//  Full Playlists page reached from Home -> Playlists -> "查看全部".
//

import AppKit
import MotionKit
import SwiftUI

private struct PlaylistDeletionRequest: Identifiable {
    let playlist: Playlist
    var id: UUID { playlist.id }
}

struct AllPlaylistsView: View {
    let pageController: PlaylistPageController

    @Environment(LibraryViewModel.self) private var libraryVM
    @Environment(UIStateViewModel.self) private var uiState
    @Environment(PlaybackCoordinator.self) private var playbackCoordinator
    @Environment(LibraryCacheServices.self) private var cacheServices
    @EnvironmentObject private var themeStore: ThemeStore

    @State private var deletionRequest: PlaylistDeletionRequest?
    @State private var toolbarTopInset: CGFloat = 0
    @State private var scrollPositionID: UUID?
    @State private var isUserScrollActive = false
    @State private var pendingUserPosition: UUID?

    var body: some View {
        let palette = themeStore.appForegroundPalette
        let primary = palette.primaryColor
        let secondary = palette.secondaryColor
        let tertiary = palette.tertiaryColor
        let playlists = filteredPlaylists
        let visibleIDs = playlists.map(\.id)
        let customSourceIDs = customOrderSourcePlaylists.map(\.id)

        return list(
            playlists,
            primary: primary,
            secondary: secondary,
            tertiary: tertiary
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear {
            let token = FirstUseHitchDiagnostics.begin(
                "AllPlaylistsView.onAppear",
                detail: "playlists=\(libraryVM.playlists.count)"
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
            pageController.unregisterCollectionList(selection: .allPlaylists)
        }
        .alert(
            NSLocalizedString("edit.playlist.delete_confirm_title", comment: ""),
            isPresented: Binding(
                get: { deletionRequest != nil },
                set: { if !$0 { deletionRequest = nil } }
            ),
            presenting: deletionRequest
        ) { request in
            Button(
                NSLocalizedString("edit.playlist.delete_confirm", comment: ""),
                role: .destructive
            ) {
                let playlist = request.playlist
                deletionRequest = nil
                Task { await libraryVM.deletePlaylist(playlist) }
            }
            Button(
                NSLocalizedString("edit.track.cancel", comment: ""),
                role: .cancel
            ) { deletionRequest = nil }
        } message: { _ in
            Text(NSLocalizedString("edit.playlist.delete_desc", comment: ""))
        }
        .background(
            PlaylistTopChromeInsetReader(topInset: $toolbarTopInset)
                .allowsHitTesting(false)
        )
        .task {
            guard let savedID = pageController.collectionScrollPosition(for: .allPlaylists) else { return }
            try? await Task.sleep(for: .milliseconds(40))
            guard !Task.isCancelled else { return }
            scrollPositionID = savedID
        }
    }

    private func list(
        _ playlists: [Playlist],
        primary: Color,
        secondary: Color,
        tertiary: Color
    ) -> some View {
        GeometryReader { proxy in
            ScrollView(.vertical) {
                ReorderableMultiselectRowsSection(
                    rows: playlists,
                    isMultiselectMode: pageController.isMultiselectMode,
                    selectedIDs: pageController.selectedTrackIDs,
                    canReorder: pageController.canManuallyReorderCurrentCollection,
                    isSearchFiltering: isFiltering,
                    coordinateSpaceName: "playlistCollectionReorderSpace",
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
                            reason: "manual-playlist-reorder"
                        )
                    },
                    rowContent: { playlist, _, _ in
                        PlaylistListRow(
                            name: playlist.name,
                            description: playlist.userDescription,
                            trackCount: playlist.trackCount,
                            durationSeconds: playlist.totalDuration,
                            artworkIdentity: artworkIdentity(for: playlist),
                            loadArtwork: { await loadArtwork(for: playlist) },
                            titleColor: primary,
                            subtitleColor: secondary,
                            metaColor: tertiary,
                            onOpen: { handleRowTap(playlist) },
                            onPlay: { play(playlist) },
                            onDelete: { deletionRequest = PlaylistDeletionRequest(playlist: playlist) }
                        )
                        .libraryTrackDropTarget(.playlist(playlist.id), cornerRadius: 12, sinkAnchor: .center)
                    },
                    floatingContent: { playlist in
                        PlaylistListRow(
                            name: playlist.name,
                            description: playlist.userDescription,
                            trackCount: playlist.trackCount,
                            durationSeconds: playlist.totalDuration,
                            artworkIdentity: artworkIdentity(for: playlist),
                            loadArtwork: { await loadArtwork(for: playlist) },
                            titleColor: primary,
                            subtitleColor: secondary,
                            metaColor: tertiary,
                            enableSecondaryInteractions: false,
                            onOpen: {},
                            onPlay: {},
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
                        pageController.updateCollectionScrollPosition(pending, for: .allPlaylists)
                    }
                }
            }
        }
    }

    private var filteredPlaylists: [Playlist] {
        let trimmed = normalizedSearchText
        let base: [Playlist]
        if trimmed.isEmpty {
            base = libraryVM.playlists
        } else {
            base = libraryVM.playlists.filter {
                $0.name.lowercased().contains(trimmed)
                    || $0.userDescription.lowercased().contains(trimmed)
            }
        }
        return libraryVM.sortedPlaylistsForDisplay(base)
    }

    private var customOrderSourcePlaylists: [Playlist] {
        libraryVM.sortedPlaylistsForDisplay(libraryVM.playlists)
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
            selection: .allPlaylists,
            visibleItemIDs: visibleIDs,
            customOrderSourceItemIDs: customSourceIDs,
            isFiltering: isFiltering
        )
    }

    private func handleRowTap(_ playlist: Playlist) {
        if LibraryRowInput.selectionModifiersHeld { pageController.updateSelectionModifiers(held: true) }
        if pageController.isMultiselectMode {
            pageController.handleMultiselectItemTap(
                itemID: playlist.id,
                extendingRange: LibraryRowInput.isShiftPressed
            )
        } else {
            open(playlist)
        }
    }

    private func open(_ playlist: Playlist) {
        let targetID = pendingUserPosition ?? playlist.id
        pageController.updateCollectionScrollPosition(targetID, for: .allPlaylists)
        uiState.pushSelectionInHomeContext(
            .playlist(playlist.id),
            libraryVM: libraryVM
        )
    }

    private func play(_ playlist: Playlist) {
        playbackCoordinator.playRandomTracks(
            playlist.tracks,
            libraryQueueSource: .librarySelection("all-playlists-\(playlist.id.uuidString)")
        )
    }
}

// MARK: - Row artwork

extension AllPlaylistsView {
    fileprivate func artworkIdentity(for playlist: Playlist) -> String {
        let selectionIdentity = "playlist-\(playlist.id.uuidString)"
        if let revision = libraryVM.playlistArtworkRevision(playlistID: playlist.id),
           !revision.isEmpty
        {
            return "\(selectionIdentity)-artwork-\(revision)"
        }
        let signature = PlaylistArtworkGenerator.contentSignature(tracks: playlist.tracks)
        return "\(selectionIdentity)-unresolved-\(signature)"
    }

    /// Decodes the cover through the pipeline, off the main thread. Only a
    /// playlist with no persisted artwork yet goes through generation.
    fileprivate func loadArtwork(for playlist: Playlist) async -> NSImage? {
        let selectionIdentity = "playlist-\(playlist.id.uuidString)"
        let resolver = libraryVM.detailHeaderArtworkResolver
        var resolved = resolver.resolvePersistedFile(playlistID: playlist.id, selectionIdentity: selectionIdentity)
        if resolved == nil {
            resolved = await resolver.resolveDeferredArtwork(for: .playlist(
                selectionIdentity: selectionIdentity,
                playlistID: playlist.id,
                tracks: playlist.tracks
            ))
        }
        return await loadCoverImage(from: resolved, artworkIdentity: artworkIdentity(for: playlist))
    }

    private func loadCoverImage(from resolved: ResolvedHeaderArtwork?, artworkIdentity: String) async -> NSImage? {
        guard let resolved else { return nil }
        if let image = resolved.image {
            return image
        }
        return await cacheServices.playlistArtworkPipeline.load(
            PlaylistArtworkPipeline.coverRequest(artworkIdentity: artworkIdentity, fileURL: resolved.fileURL)
        )
    }
}
