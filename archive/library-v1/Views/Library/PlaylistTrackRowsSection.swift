//
//  PlaylistTrackRowsSection.swift
//  myPlayer2
//
//  Track-specific adapter for the shared multiselect/reorder row shell.
//

import AppKit
import SwiftUI
import MotionKit

struct PlaylistTrackRowsSection: View {
    @Environment(PlaybackCoordinator.self) private var playbackCoordinator
    @Environment(LibraryViewModel.self) private var libraryVM
    @Environment(LibraryCacheServices.self) private var cacheServices
    @Environment(AppSettings.self) private var settings
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.motionTokens) private var motionTokens
    @Environment(\.motionPolicy) private var motionPolicy

    let rows: [PlaylistPageRowModel]
    let queueTracks: [Track]
    let selection: LibrarySelection
    let selectionIdentity: String
    let currentTrackID: UUID?
    let pageController: PlaylistPageController
    let menuBuilder: (UUID) -> AnyView
    var rowPrimaryColor: Color = ColorTokens.textPrimary
    var rowSecondaryColor: Color = ColorTokens.textSecondary
    var rowTertiaryColor: Color = ColorTokens.textTertiary

    // Table cells are separate hosting roots. Their foregrounds and appearance
    // must come from the same owner, including during an AppKit appearance change.
    private var colorScheme: ColorScheme { themeStore.colorScheme }

    var body: some View {
        let _ = LyricsRuntimeProfile.markBody("PlaylistTrackRowsSection.body")
        let _ = ContextMenuDiagnostics.markBodyUpdate(
            "contextMenu.hostBodyUpdate",
            detail: "surface=PlaylistTrackRowsSection, rows=\(rows.count), current=\(FirstUseHitchDiagnostics.trackIDPrefix(currentTrackID))"
        )

        reorderableRows
    }

    private var reorderableRows: some View {
        Group {
            if pageController.isMultiselectMode {
                swiftUIRows
                    .transition(.identity)
            } else {
                appKitRows
                    .transition(.identity)
            }
        }
        .animation(nil, value: pageController.isMultiselectMode)
    }

    private var swiftUIRows: some View {
        let trackNumbers = albumRowNumbers
        return ReorderableMultiselectRowsSection(
            rows: rows,
            isMultiselectMode: pageController.isMultiselectMode,
            selectedIDs: pageController.selectedTrackIDs,
            canReorder: pageController.canManuallyReorderCurrentTracks,
            trackDragPayload: { ids in
                LibraryTrackDragPayload(
                    sessionID: libraryVM.trackDragSessionID,
                    sourceSelectionIdentity: selectionIdentity,
                    trackIDs: ids
                )
            },
            isSearchFiltering: pageController.isSearchFilteringTracks,
            coordinateSpaceName: "playlistTrackReorderSpace",
            rowCornerRadius: Constants.Layout.TrackRow.cornerRadius,
            bottomSpacerHeight: 160,
            badgeText: { "\($0)" },
            rowHeight: rowHeight(for:),
            onClearSelection: {
                guard libraryVM.currentSelection == selection,
                      pageController.toolbarSelectionIdentity == selectionIdentity else { return }
                pageController.clearMultiselectState()
            },
            onBeginReorder: {
                pageController.setNativeTrackDragActive(true)
            },
            onEndReorder: {
                pageController.setNativeTrackDragActive(false)
            },
            onCommitOrder: { orderedIDs in
                pageController.commitManualTrackOrder(
                    orderedTrackIDs: orderedIDs,
                    reason: "manual-track-reorder"
                )
            },
            rowContent: { row, isSelected, continuity in
                trackRow(
                    row,
                    isSelected: isSelected,
                    selectionContinuity: continuity,
                    leadingIndexText: trackNumbers?[row.id]
                )
            },
            floatingContent: { row in
                floatingTrackCard(row, leadingIndexText: trackNumbers?[row.id])
            }
        )
    }

    private var appKitRows: some View {
        let trackNumbers = albumRowNumbers
        var rowIDsHasher = Hasher()
        rowIDsHasher.combine(rows.count)
        for row in rows {
            rowIDsHasher.combine(row.id)
        }

        let rowHeightSum = rows.reduce(CGFloat.zero) { $0 + rowHeight(for: $1) }
        let bottomSpacerHeight: CGFloat = 160
        let contentHeight = rowHeightSum + bottomSpacerHeight
        let dataRevision = AppKitPlaylistRowsDataRevision(
            selectionIdentity: selectionIdentity,
            searchText: pageController.searchText,
            sourceFingerprint: pageController.page?.sourceFingerprint ?? "",
            rowIDsHash: rowIDsHasher.finalize()
        )
        let presentation = AppKitPlaylistRowsPresentation(
            currentTrackID: currentTrackID,
            revealHighlightTrackID: pageController.revealHighlightTrackID,
            interactionsEnabled: pageController.areRowSecondaryInteractionsEnabled,
            artworkLoadingEnabled: pageController.areRowArtworkLoadsEnabled,
            trackDragActive: pageController.isNativeTrackDragActive,
            colorScheme: colorScheme,
            accentColor: themeStore.accentColor,
            primaryColor: rowPrimaryColor,
            secondaryColor: rowSecondaryColor,
            tertiaryColor: rowTertiaryColor,
            artworkTintMode: settings.artworkTintMode
        )

        return ZStack(alignment: .topLeading) {
            // Keep lightweight, eagerly measured anchors so scroll targets
            // retain exact cumulative row positions as the AppKit table reuses
            // cells. AppKit draws the rows over these transparent anchors.
            VStack(spacing: 0) {
                ForEach(rows) { row in
                    Color.clear
                        .frame(maxWidth: .infinity)
                        .frame(height: rowHeight(for: row))
                        .id(row.id)
                }
                Color.clear.frame(height: bottomSpacerHeight)
            }
            .frame(height: contentHeight, alignment: .top)
            .scrollTargetLayout()
            .accessibilityHidden(true)
            .allowsHitTesting(false)

            TrackRowsTable(
                rowCount: rows.count,
                dataRevision: dataRevision,
                presentation: presentation,
                holdsUpdates: presentation.trackDragActive,
                rowID: { AnyHashable(rows[$0].id) },
                rowHeight: { rowHeight(for: rows[$0]) },
                rowContent: { index in
                    let row = rows[index]
                    return trackRow(
                        row,
                        isSelected: false,
                        selectionContinuity: .isolated,
                        leadingIndexText: trackNumbers?[row.id]
                    )
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(height: rowHeight(for: row), alignment: .leading)
                },
                onRowPrepared: { index in
                    pageController.prepareRowArtwork(at: index)
                }
            )
            .frame(maxWidth: .infinity)
            .frame(height: contentHeight)
        }
    }

    private func trackRow(
        _ row: PlaylistPageRowModel,
        isSelected: Bool,
        selectionContinuity: TrackRowSelectionContinuity,
        leadingIndexText: String?
    ) -> some View {
        TrackRowView(
            model: row.trackRowModel,
            isPlaying: currentTrackID == row.id,
            isSelected: isSelected,
            selectionContinuity: selectionContinuity,
            showsSelectionBackground: false,
            enableSecondaryInteractions: pageController.areRowSecondaryInteractionsEnabled,
            enableArtworkLoading: pageController.areRowArtworkLoadsEnabled,
            revealHighlight: pageController.revealHighlightTrackID == row.id,
            leadingIndexText: leadingIndexText,
            showsArtwork: showsTrackArtwork,
            onTap: { isShiftPressed in
                if LibraryRowInput.selectionModifiersHeld { pageController.updateSelectionModifiers(held: true) }
                if pageController.isMultiselectMode {
                    pageController.handleMultiselectRowTap(
                        trackID: row.id,
                        extendingRange: isShiftPressed
                    )
                } else {
                    guard let track = pageController.latestTrackFromLibrary(trackID: row.id) else { return }
                    if case .album = selection {
                        let startIndex = pageController.queueStartIndex(for: row.id)
                        playbackCoordinator.playTracks(
                            queueTracks,
                            startingAt: startIndex,
                            libraryQueueSource: .librarySelection(selectionIdentity),
                            startPolicy: .forceSequentialTemporary
                        )
                        return
                    }
                    playbackCoordinator.playTrack(
                        track,
                        inQueueFrom: queueTracks,
                        libraryQueueSource: .librarySelection(selectionIdentity)
                    )
                }
            },
            onLyricSnippetTap: {
                guard let startTime = row.lyricSnippetStartTime,
                      let track = pageController.latestTrackFromLibrary(trackID: row.id)
                else { return }
                if case .album = selection {
                    let startIndex = pageController.queueStartIndex(for: row.id)
                    playbackCoordinator.playTracks(
                        queueTracks,
                        startingAt: startIndex,
                        seekTo: startTime,
                        libraryQueueSource: .librarySelection(selectionIdentity),
                        startPolicy: .forceSequentialTemporary
                    )
                    return
                }
                playbackCoordinator.playTrack(
                    track,
                    inQueueFrom: queueTracks,
                    seekTo: startTime,
                    libraryQueueSource: .librarySelection(selectionIdentity)
                )
            },
            onRevealHighlightFinished: {
                pageController.clearRevealHighlight(for: row.id)
            },
            rowPrimaryColor: rowPrimaryColor,
            rowSecondaryColor: rowSecondaryColor,
            rowTertiaryColor: rowTertiaryColor,
            artworkTintMode: settings.artworkTintMode,
            rowColorScheme: colorScheme
        ) {
            menuBuilder(row.id)
        }
        .equatable()
        .libraryTrackDrag(
            isEnabled: !pageController.isMultiselectMode,
            title: row.trackRowModel.title,
            onSessionChanged: { pageController.setNativeTrackDragActive($0) },
            onSinkDropCompleted: {
                guard libraryVM.currentSelection == selection,
                      pageController.toolbarSelectionIdentity == selectionIdentity else { return }
                pageController.clearMultiselectState()
            },
            previewContent: AnyView(floatingTrackCard(row, leadingIndexText: leadingIndexText)),
            previewHeight: rowHeight(for: row)
        ) {
            LibraryTrackDragPayload(
                sessionID: libraryVM.trackDragSessionID,
                sourceSelectionIdentity: selectionIdentity,
                trackIDs: LibraryTrackDragPayload.draggedIDs(
                    startingAt: row.id,
                    selectedIDs: pageController.selectedTrackIDs,
                    orderedIDs: rows.map(\.id)
                )
            )
        }
        // NSHostingView does not inherit SwiftUI environment values from the
        // view that created its rootView. Keep the hosted AppKit table cells
        // in the same presentation and service environment as native rows.
        .environment(playbackCoordinator)
        .environment(libraryVM)
        .environment(settings)
        .environment(cacheServices)
        .environmentObject(themeStore)
        .environment(\.libraryPresentedAccentColor, themeStore.accentColor)
        .tint(themeStore.accentColor)
        .accentColor(themeStore.accentColor)
        .environment(\.colorScheme, colorScheme)
        .environment(\.motionTokens, motionTokens)
        .environment(\.motionPolicy, motionPolicy)
    }

    private func floatingTrackCard(
        _ row: PlaylistPageRowModel,
        leadingIndexText: String?
    ) -> some View {
        TrackRowView(
            model: row.trackRowModel,
            isPlaying: currentTrackID == row.id,
            isSelected: true,
            enableSecondaryInteractions: false,
            enableArtworkLoading: pageController.areRowArtworkLoadsEnabled,
            leadingIndexText: leadingIndexText,
            showsArtwork: showsTrackArtwork,
            onTap: { _ in },
            rowPrimaryColor: rowPrimaryColor,
            rowSecondaryColor: rowSecondaryColor,
            rowTertiaryColor: rowTertiaryColor,
            artworkTintMode: settings.artworkTintMode,
            rowColorScheme: colorScheme
        ) {
            EmptyView()
        }
        .equatable()
        .environment(cacheServices)
        .environmentObject(themeStore)
        .environment(\.libraryPresentedAccentColor, themeStore.accentColor)
        .tint(themeStore.accentColor)
        .accentColor(themeStore.accentColor)
        .environment(\.colorScheme, colorScheme)
        .environment(\.motionTokens, motionTokens)
        .environment(\.motionPolicy, motionPolicy)
    }

    /// Album pages use the catalog position as the row's identifying mark.
    /// Repeating the album cover on every row adds no information there, so
    /// the shared row leaves that column to the number.
    private var showsTrackArtwork: Bool {
        if case .album = selection { return false }
        return true
    }

    /// Album pages number their rows. After an online catalog lookup the
    /// number is the absolute catalog position, so missing tracks leave gaps;
    /// an album that never consulted the catalog uses 1...n without gaps.
    private var albumRowNumbers: [UUID: String]? {
        guard case .album(let key) = selection else { return nil }
        if libraryVM.trackSortKey == .custom,
           let entry = libraryVM.albumEntries.first(where: { $0.canonicalKey == key }),
           let catalogNumbers = entry.catalogTrackNumbers,
           !catalogNumbers.isEmpty {
            var numbers: [UUID: String] = [:]
            numbers.reserveCapacity(queueTracks.count)
            for track in queueTracks {
                numbers[track.id] = catalogNumbers[track.id].map(String.init) ?? "–"
            }
            return numbers
        }

        var numbers: [UUID: String] = [:]
        numbers.reserveCapacity(queueTracks.count)
        for (index, track) in queueTracks.enumerated() {
            numbers[track.id] = String(index + 1)
        }
        return numbers
    }

    private func rowHeight(for row: PlaylistPageRowModel) -> CGFloat {
        let snippet = row.lyricSnippetLine?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return snippet.isEmpty
            ? Constants.Layout.TrackRow.height
            : Constants.Layout.TrackRow.lyricSnippetHeight
    }
}

private struct AppKitPlaylistRowsDataRevision: Equatable {
    let selectionIdentity: String
    let searchText: String
    let sourceFingerprint: String
    let rowIDsHash: Int
}

private struct AppKitPlaylistRowsPresentation: Equatable {
    let currentTrackID: UUID?
    let revealHighlightTrackID: UUID?
    let interactionsEnabled: Bool
    let artworkLoadingEnabled: Bool
    let trackDragActive: Bool
    let colorScheme: ColorScheme
    let accentColor: Color
    let primaryColor: Color
    let secondaryColor: Color
    let tertiaryColor: Color
    let artworkTintMode: AppSettings.ArtworkTintMode
}
