//
//  HomeV1Source.swift
//  kmgccc_player
//
//  Home on a v1 library: items and actions from `HomeViewModel` and
//  `LibraryViewModel`, the edit and delete sheets the v1 menus open, and
//  the v1 artwork chains. Archived with the v1 read paths (4a step 10).
//

import AppKit
import Observation
import SwiftUI

// MARK: - Artwork identities and loaders

enum HomeV1Artwork {
    /// The cover file's path, size and modification time, or the embedded
    /// bytes' fingerprint. Probes the file system.
    @MainActor
    static func trackIdentity(_ track: Track) -> String {
        let artwork: String
        if let snapshot = track.existingArtworkFileSnapshot() {
            artwork = [
                snapshot.url.standardizedFileURL.path,
                String(snapshot.fileSize),
                String(snapshot.modificationTimeNanoseconds),
            ].joined(separator: "|")
        } else {
            artwork = "\(track.artworkFileName ?? "embedded")|\(ArtworkDataFingerprint.sampledString(for: track.artworkData))"
        }
        return "\(track.id.uuidString)|\(artwork)"
    }

    @MainActor
    static func albumIdentity(_ album: AlbumEntry) -> String {
        "\(album.id.uuidString)|\(album.updatedAt.timeIntervalSince1970)|\(album.artworkFileName ?? "fallback")"
    }

    @MainActor
    static func artistIdentity(_ artist: ArtistEntry) -> String {
        "\(artist.id.uuidString)|\(artist.updatedAt.timeIntervalSince1970)|\(artist.artworkFileName ?? "generated")"
    }

    @MainActor
    static func image(
        for subject: HomeArtworkSubject,
        pixelSide: Int,
        libraryVM: LibraryViewModel,
        cacheServices: LibraryCacheServices
    ) async -> NSImage? {
        let size = CGSize(width: pixelSide, height: pixelSide)
        let store = cacheServices.artworkDerivativeStore
        switch subject {
        case .album(let key):
            guard let album = libraryVM.albumEntries.first(where: { $0.canonicalKey == key }) else { return nil }
            if let data = album.artworkData, !data.isEmpty {
                return await decode(data, owner: album.id, size: size, store: store)
            }
            if let url = album.artworkFileURL, let image = await decode(url, size: size, store: store) {
                return image
            }
            guard let first = libraryVM.firstTrack(forAlbumGroupKey: key) else { return nil }
            if let url = first.existingArtworkURL() {
                return await decode(url, size: size, store: store)
            }
            guard let data = await first.loadArtworkDataOffMainIfNeeded(), !data.isEmpty else { return nil }
            return await decode(data, owner: album.id, size: size, store: store)

        case .artist(let canonicalName):
            guard let artist = libraryVM.artistEntries.first(where: { $0.canonicalName == canonicalName }) else { return nil }
            if let data = artist.artworkData, !data.isEmpty {
                return await decode(data, owner: artist.id, size: size, store: store)
            }
            if let url = artist.artworkFileURL, let image = await decode(url, size: size, store: store) {
                return image
            }
            let sources = libraryVM.allTracks
                .filter { LibraryNormalization.containsArtist(canonicalName, in: $0) }
                .prefix(8)
                .map { $0.artistArtworkSource() }
            return await ArtistArtworkGenerator.shared.generateArtwork(
                artistName: artist.displayName,
                trackSources: Array(sources),
                pixelSide: pixelSide
            )

        case .playlist(let id):
            guard let playlist = libraryVM.playlists.first(where: { $0.id == id }) else { return nil }
            let identity = playlistIdentity(playlist, libraryVM: libraryVM)
            let selectionIdentity = "playlist-\(id)"
            let resolver = libraryVM.detailHeaderArtworkResolver
            var resolved = resolver.resolvePersistedFile(playlistID: id, selectionIdentity: selectionIdentity)
            if resolved == nil {
                resolved = await resolver.resolveDeferredArtwork(for: .playlist(
                    selectionIdentity: selectionIdentity,
                    playlistID: id,
                    tracks: playlist.tracks
                ))
            }
            guard let resolved else { return nil }
            if let image = resolved.image { return image }
            return await cacheServices.playlistArtworkPipeline.load(
                PlaylistArtworkPipeline.coverRequest(artworkIdentity: identity, fileURL: resolved.fileURL)
            )

        case .track(let id):
            guard let track = libraryVM.visibleTrack(id: id) else { return nil }
            if let url = track.existingArtworkURL() {
                return await decode(url, size: size, store: store)
            }
            var data = track.artworkData
            if data?.isEmpty ?? true {
                data = await track.loadArtworkDataOffMainIfNeeded()
            }
            guard let data, !data.isEmpty else { return nil }
            return await decode(data, owner: id, size: size, store: store)
        }
    }

    @MainActor
    static func heroArtwork(_ id: UUID, libraryVM: LibraryViewModel) async -> HomeHeroArtwork? {
        guard let track = libraryVM.visibleTrack(id: id) else { return nil }
        if let url = track.existingArtworkURL() { return .file(url) }
        guard let data = await track.loadArtworkDataOffMainIfNeeded(), !data.isEmpty else { return nil }
        return .data(data)
    }

    @MainActor
    static func playlistIdentity(_ playlist: Playlist, libraryVM: LibraryViewModel) -> String {
        HomeArtworkPreheater.playlistHeaderIdentity(
            for: playlist,
            revision: libraryVM.playlistArtworkRevision(playlistID: playlist.id)
        )
    }

    private static func decode(
        _ url: URL,
        size: CGSize,
        store: ArtworkDerivativeCacheStore
    ) async -> NSImage? {
        await ArtworkLoader.loadImage(
            fileURL: url,
            cacheKey: ArtworkLoader.fileCacheKey(fileURL: url, targetPixelSize: size),
            targetPixelSize: size,
            derivativeStore: store
        )
    }

    private static func decode(
        _ data: Data,
        owner: UUID,
        size: CGSize,
        store: ArtworkDerivativeCacheStore
    ) async -> NSImage? {
        await ArtworkLoader.loadImage(
            artworkData: data,
            cacheKey: ArtworkLoader.cacheKey(
                trackID: owner,
                checksum: ArtworkLoader.checksum(for: data),
                targetPixelSize: size
            ),
            targetPixelSize: size,
            derivativeStore: store
        )
    }
}

// MARK: - Items

extension HomeViewModel {
    func content(libraryVM: LibraryViewModel) -> HomeContent {
        let featuredPlaylist = HomePlaylistsSection.featuredIndex(in: playlists.map(\.trackCount))
            .map { playlists[$0].id }
        return HomeContent(
            hero: heroTrack.map { track in
                HomeTrackItem(
                    v1: track,
                    stats: libraryVM.preferenceStats(for: track.id),
                    description: Self.heroDescription(track, libraryVM: libraryVM),
                    artworkIdentity: HomeV1Artwork.trackIdentity(track)
                )
            },
            artists: artists.map { artist in
                HomeArtistItem(
                    id: artist.canonicalName,
                    name: artist.displayName,
                    trackCount: artist.trackCount,
                    artworkIdentity: HomeV1Artwork.artistIdentity(artist)
                )
            },
            albums: albums.map { album in
                HomeAlbumItem(
                    id: album.canonicalKey,
                    title: album.displayTitle,
                    artist: album.presentationArtistDisplayName,
                    artworkIdentity: HomeV1Artwork.albumIdentity(album)
                )
            },
            playlists: playlists.map { playlist in
                // Only the featured card shows previews.
                let previews = playlist.id == featuredPlaylist
                    ? HomePlaylistPreviewCache.shared.previewTracks(
                        for: playlist,
                        limit: HomePlaylistItem.previewLimit,
                        preferenceStats: { libraryVM.preferenceStats(for: $0) }
                    )
                    : []
                return HomePlaylistItem(
                    id: playlist.id,
                    name: playlist.name,
                    description: playlist.userDescription,
                    trackCount: playlist.trackCount,
                    artworkIdentity: HomeV1Artwork.playlistIdentity(playlist, libraryVM: libraryVM),
                    previews: previews.map { track in
                        HomeTrackItem(v1: track, stats: libraryVM.preferenceStats(for: track.id),
                                      artworkIdentity: track.id.uuidString)
                    }
                )
            },
            ranking: preferenceRanking.map { item in
                HomeTrackItem(
                    id: item.id,
                    title: item.title,
                    artist: item.artist,
                    album: item.track.album,
                    durationSeconds: item.track.duration,
                    playCount: item.playCount,
                    preferenceScore: item.score,
                    artworkIdentity: item.id.uuidString
                )
            },
            stats: HomeListeningStats(
                totalTrackCount: totalTrackCount,
                weeklyPlayCount: weeklyPlayCount,
                weeklyListeningSeconds: weeklyListeningSeconds,
                weeklyFavoriteArtistName: weeklyFavoriteArtistName,
                weeklyFavoriteArtistPlayCount: weeklyFavoriteArtistPlayCount
            ),
            dailyListening: dailyListeningMap
        )
    }

    private static func heroDescription(_ track: Track, libraryVM: LibraryViewModel) -> String {
        let own = track.userDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if !own.isEmpty { return own }
        return libraryVM.albumEntries
            .first { $0.canonicalKey == track.albumGroupKey }?
            .description
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}

private extension HomeTrackItem {
    @MainActor
    init(v1 track: Track, stats: TrackPreferenceStats, description: String = "", artworkIdentity: String) {
        self.init(
            id: track.id,
            title: track.title,
            artist: track.artist,
            album: track.album,
            durationSeconds: track.duration,
            playCount: stats.playCount,
            preferenceScore: stats.preferenceScoreCache,
            description: description,
            artworkIdentity: artworkIdentity
        )
    }
}

// MARK: - Actions

/// The v1 menus' edit and delete requests, presented by `HomeV1EditingHost`.
@MainActor
@Observable
final class HomeV1Editing {
    var album: AlbumEntry?
    var albumDeletion: AlbumEntry?
    var artist: ArtistEntry?
    var artistDeletion: ArtistEntry?
    var playlistDeletion: Playlist?
    var track: Track?
    var trackDeletion: TrackDeletionConfirmationRequest?
}

extension HomeActions {
    static func v1(
        libraryVM: LibraryViewModel,
        homeVM: HomeViewModel,
        uiState: UIStateViewModel,
        coordinator: PlaybackCoordinator,
        cacheServices: LibraryCacheServices,
        editing: HomeV1Editing
    ) -> HomeActions {
        func album(_ key: String) -> AlbumEntry? { libraryVM.albumEntries.first { $0.canonicalKey == key } }
        func artist(_ name: String) -> ArtistEntry? { libraryVM.artistEntries.first { $0.canonicalName == name } }
        func playlist(_ id: UUID) -> Playlist? { libraryVM.playlists.first { $0.id == id } }

        return HomeActions(
            open: { destination in
                let target: LibrarySelection
                switch destination {
                case .album(let key):
                    if let entry = album(key) { libraryVM.selectedAlbumName = entry.displayTitle }
                    target = .album(key)
                case .artist(let name): target = .artist(name)
                case .playlist(let id): target = .playlist(id)
                case .allAlbums: target = .allAlbums
                case .allArtists: target = .allArtists
                case .allPlaylists: target = .allPlaylists
                }
                uiState.navigateFromHome(to: target, libraryVM: libraryVM)
            },
            playAlbum: { key in
                coordinator.playTracks(
                    libraryVM.tracksForAlbumInDisplayOrder(key),
                    libraryQueueSource: .librarySelection("home-album-\(key)"),
                    startPolicy: .forceSequentialTemporary
                )
            },
            playArtist: { name in
                coordinator.playRandomTracks(
                    libraryVM.allTracks.filter { LibraryNormalization.containsArtist(name, in: $0) },
                    libraryQueueSource: .librarySelection("home-artist-\(name)")
                )
            },
            playPlaylist: { id in
                guard let playlist = playlist(id) else { return }
                coordinator.playRandomTracks(
                    playlist.tracks,
                    libraryQueueSource: .librarySelection("home-playlist-\(id.uuidString)")
                )
            },
            playTrack: { id, queue in
                guard let track = libraryVM.visibleTrack(id: id) else { return }
                let tracks: [Track]
                let source: String
                switch queue {
                case .library:
                    tracks = libraryVM.allTracks.filter { $0.availability != .missing }
                    source = "home"
                case .ranking(let ids):
                    tracks = ids.compactMap { libraryVM.visibleTrack(id: $0) }
                    source = "home"
                case .playlist(let playlistID):
                    tracks = playlist(playlistID)?.tracks ?? []
                    source = "home-playlist-\(playlistID.uuidString)"
                }
                guard !tracks.isEmpty else { return }
                coordinator.playTrack(track, inQueueFrom: tracks, libraryQueueSource: .librarySelection(source))
            },
            canPlayNext: { coordinator.canInsertTracksAfterCurrent },
            playNext: { id in
                guard let track = libraryVM.visibleTrack(id: id) else { return }
                _ = coordinator.insertTracksAfterCurrent([track])
            },
            switchHero: { homeVM.switchHeroTrack(from: libraryVM) },
            artwork: { subject, pixelSide in
                await HomeV1Artwork.image(for: subject, pixelSide: pixelSide, libraryVM: libraryVM, cacheServices: cacheServices)
            },
            heroArtwork: { id in await HomeV1Artwork.heroArtwork(id, libraryVM: libraryVM) },
            showHistory: { uiState.showPlaybackHistory(for: $0) },
            trackMenu: { id, play in
                guard let track = libraryVM.visibleTrack(id: id) else { return AnyView(EmptyView()) }
                return AnyView(TrackActionMenuContent(
                    track: track,
                    selectedPlaylistID: nil,
                    onPlay: play,
                    onPlayNext: coordinator.canInsertTracksAfterCurrent
                        ? { coordinator.insertTracksAfterCurrent([track]) }
                        : nil,
                    onEditTrack: { editing.track = $0 },
                    onDeleteFromLibraryRequest: { editing.trackDeletion = TrackDeletionConfirmationRequest(tracks: [$0]) }
                ))
            },
            trackDragPayload: { id in
                LibraryTrackDragPayload(sessionID: libraryVM.trackDragSessionID, trackIDs: [id])
            },
            editAlbum: { editing.album = album($0) },
            deleteAlbum: { editing.albumDeletion = album($0) },
            editArtist: { editing.artist = artist($0) },
            deleteArtist: { editing.artistDeletion = artist($0) },
            deletePlaylist: { editing.playlistDeletion = playlist($0) }
        )
    }
}

// MARK: - Sheets and confirmations

struct HomeV1EditingHost: ViewModifier {
    @Bindable var editing: HomeV1Editing
    let libraryVM: LibraryViewModel

    func body(content: Content) -> some View {
        content
            .sheet(item: $editing.album) { entry in
                AlbumInfoEditSheet(entry: entry) {}
                    .presentationSizing(.page)
            }
            .sheet(item: $editing.artist) { entry in
                ArtistInfoEditSheet(entry: entry) {}
                    .presentationSizing(.page)
            }
            .sheet(item: $editing.track) { track in
                TrackEditSheet(track: track)
                    .environmentObject(ThemeStore.shared)
            }
            .trackDeletionConfirmation(item: $editing.trackDeletion) { tracks in
                Task { await libraryVM.deleteTracks(tracks) }
            }
            .alert(
                NSLocalizedString("sidebar.delete_album_confirm_title", comment: ""),
                isPresented: isPresented($editing.albumDeletion),
                presenting: editing.albumDeletion
            ) { entry in
                Button(NSLocalizedString("sidebar.delete_album", comment: ""), role: .destructive) {
                    editing.albumDeletion = nil
                    Task { await libraryVM.deleteAlbum(entry) }
                }
                Button(NSLocalizedString("edit.track.cancel", comment: ""), role: .cancel) {
                    editing.albumDeletion = nil
                }
            } message: { entry in
                Text(String(
                    format: NSLocalizedString("sidebar.delete_album_confirm_message", comment: ""),
                    entry.displayTitle,
                    entry.trackCount
                ))
            }
            .alert(
                NSLocalizedString("sidebar.delete_artist_confirm_title", comment: ""),
                isPresented: isPresented($editing.artistDeletion),
                presenting: editing.artistDeletion
            ) { entry in
                Button(NSLocalizedString("sidebar.delete_artist", comment: ""), role: .destructive) {
                    editing.artistDeletion = nil
                    Task { await libraryVM.deleteArtist(entry) }
                }
                Button(NSLocalizedString("edit.track.cancel", comment: ""), role: .cancel) {
                    editing.artistDeletion = nil
                }
            } message: { entry in
                Text(String(
                    format: NSLocalizedString("sidebar.delete_artist_confirm_message", comment: ""),
                    entry.displayName,
                    entry.trackCount
                ))
            }
            .alert(
                NSLocalizedString("edit.playlist.delete_confirm_title", comment: ""),
                isPresented: isPresented($editing.playlistDeletion),
                presenting: editing.playlistDeletion
            ) { playlist in
                Button(NSLocalizedString("edit.playlist.delete_confirm", comment: ""), role: .destructive) {
                    editing.playlistDeletion = nil
                    Task { await libraryVM.deletePlaylist(playlist) }
                }
                Button(NSLocalizedString("edit.track.cancel", comment: ""), role: .cancel) {
                    editing.playlistDeletion = nil
                }
            } message: { _ in
                Text(NSLocalizedString("edit.playlist.delete_desc", comment: ""))
            }
    }

    private func isPresented<Value>(_ binding: Binding<Value?>) -> Binding<Bool> {
        Binding(get: { binding.wrappedValue != nil }, set: { if !$0 { binding.wrappedValue = nil } })
    }
}

// MARK: - Playlist previews

@MainActor
final class HomePlaylistPreviewCache {
    static let shared = HomePlaylistPreviewCache()

    private struct Key: Hashable {
        let playlistID: UUID
        let trackSignature: Int
        let limit: Int
    }

    private var cached: [Key: [Track]] = [:]

    func previewTracks(
        for playlist: Playlist,
        limit: Int,
        preferenceStats: (UUID) -> TrackPreferenceStats
    ) -> [Track] {
        let key = Key(
            playlistID: playlist.id,
            trackSignature: trackSignature(for: playlist),
            limit: limit
        )
        if let tracks = cached[key] {
            return tracks
        }

        let tracks = Array(
            playlist.tracks
                .enumerated()
                .filter { $0.element.isPlayable && $0.element.hasArtworkSource }
                .sorted { lhs, rhs in
                    let lhsScore = preferenceScore(for: lhs.element, stats: preferenceStats(lhs.element.id))
                    let rhsScore = preferenceScore(for: rhs.element, stats: preferenceStats(rhs.element.id))
                    if lhsScore != rhsScore {
                        return lhsScore > rhsScore
                    }
                    return lhs.offset < rhs.offset
                }
                .map(\.element)
                .prefix(limit)
        )

        if cached.count > 80 {
            cached.removeAll(keepingCapacity: true)
        }
        cached[key] = tracks
        return tracks
    }

    private func trackSignature(for playlist: Playlist) -> Int {
        var hasher = Hasher()
        hasher.combine(playlist.tracks.count)
        for track in playlist.tracks {
            hasher.combine(track.id)
            hasher.combine(track.artworkFileName)
        }
        return hasher.finalize()
    }

    private func preferenceScore(for track: Track, stats: TrackPreferenceStats) -> Double {
        PreferenceScorerV2.calculateScore(
            stats: stats,
            duration: track.duration,
            manualLikeState: stats.manualLikeState
        ).finalPreference
    }
}

private extension Track {
    var hasArtworkSource: Bool {
        if let artworkData, !artworkData.isEmpty { return true }
        return existingArtworkURL() != nil
    }
}
