//
//  StoreHomeModel.swift
//  kmgccc_player
//
//  Home on a v2 library (design §8.1 A). The rails are the collection
//  lists in their All-page order; the listening footprint is a snapshot
//  taken each time Home shows, as in v1, so a play never rebuilds the page
//  while it is open; the featured track is a weighted pick kept for six
//  hours or until it is switched or deleted.
//

import AppKit
import Foundation
import MuciLibraryStore
import Observation

@MainActor
@Observable
final class StoreHomeModel {
    static let albumLimit = 20
    static let artistLimit = 15
    static let playlistLimit = 20
    private static let heroLifetime: TimeInterval = 6 * 60 * 60

    let listening = LiveQueryModel<HomeListening>()
    let hero = LiveQueryModel<HomeHeroTrack?>()
    let previews = LiveQueryModel<[String: [HomeTrack]]>()

    @ObservationIgnored private weak var session: StoreLibrarySession?
    @ObservationIgnored private var heroID: String?
    @ObservationIgnored private var heroPickedAt: Date?
    @ObservationIgnored private var previewIDs: [String]?
    @ObservationIgnored private var isShowing = false

    init(session: StoreLibrarySession) {
        self.session = session
    }

    /// Before the first footprint arrives Home shows a progress view.
    var isPreparing: Bool { listening.value == nil && listening.failure == nil }

    // MARK: Showing

    func show() {
        guard let session, let collections = session.collections, let browse = session.browse else { return }
        isShowing = true
        collections.show(.albums, for: .home, orders: browse.collectionOrders)
        collections.show(.artists, for: .home, orders: browse.collectionOrders)
        collections.show(.playlists, for: .home, orders: browse.collectionOrders)
        if listening.value == nil, listening.failure == nil {
            // Only the track count follows the library while Home is open.
            listening.start(session: session, dependency: ChangeDependency(membership: .all), debounce: .seconds(1)) { store in
                let calendar = Calendar.current
                let week = calendar.dateInterval(of: .weekOfYear, for: Date())
                    ?? DateInterval(start: calendar.startOfDay(for: Date()), duration: 7 * 86_400)
                return try store.homeListening(week: week, calendar: calendar)
            }
        } else {
            listening.refresh()
        }
        if heroID == nil || heroPickedAt.map({ Date().timeIntervalSince($0) >= Self.heroLifetime }) ?? true {
            pickHero(excluding: nil)
        }
    }

    func hide() {
        guard isShowing, let collections = session?.collections else { return }
        isShowing = false
        collections.hide(.albums, for: .home)
        collections.hide(.artists, for: .home)
        collections.hide(.playlists, for: .home)
    }

    /// Sort choices changed while Home shows.
    func ordersChanged() {
        guard isShowing, let session, let collections = session.collections, let browse = session.browse else { return }
        collections.show(.albums, for: .home, orders: browse.collectionOrders)
        collections.show(.artists, for: .home, orders: browse.collectionOrders)
        collections.show(.playlists, for: .home, orders: browse.collectionOrders)
    }

    /// The featured card's previews for the playlists on Home.
    func showPreviews(for playlistIDs: [String]) {
        guard let session, playlistIDs != previewIDs else { return }
        previewIDs = playlistIDs
        let limit = HomePlaylistItem.previewLimit
        previews.start(session: session, debounce: .milliseconds(300), classify: { batch in
            // Membership, availability and covers; not preference, which
            // moves with every play.
            let dependency = ChangeDependency(rows: true, collections: [.playlists])
            return batch.resources.isEmpty && dependency.invalidation(by: batch) == .none ? .none : .all
        }) { store in
            try store.playlistPreviews(playlistIDs, limit: limit)
        }
    }

    // MARK: Content

    func content(collections: LibraryCollectionsModel) -> HomeContent {
        let listening = listening.value
        return HomeContent(
            hero: hero.value.flatMap { $0 }.flatMap { hero in
                Self.item(hero.track, description: hero.description)
            },
            artists: (collections.artists.value ?? []).prefix(Self.artistLimit).map { artist in
                HomeArtistItem(id: artist.id, name: artist.name, trackCount: artist.trackCount,
                               artworkIdentity: Self.artistArtworkIdentity(artist))
            },
            albums: (collections.albums.value ?? []).prefix(Self.albumLimit).map { album in
                HomeAlbumItem(id: album.id, title: album.title, artist: album.artist,
                              artworkIdentity: album.artworkHash ?? "none:\(album.id)")
            },
            playlists: (collections.playlists.value ?? []).prefix(Self.playlistLimit).compactMap { playlist in
                guard let id = UUID(uuidString: playlist.id) else { return nil }
                return HomePlaylistItem(
                    id: id, name: playlist.name, description: playlist.description, trackCount: playlist.trackCount,
                    artworkIdentity: "playlist-\(playlist.id)-artwork-\(playlist.artworkHash ?? "none")",
                    previews: (previews.value?[playlist.id] ?? []).compactMap { Self.item($0) })
            },
            ranking: (listening?.ranking ?? []).compactMap { Self.item($0) },
            stats: HomeListeningStats(
                totalTrackCount: listening?.trackCount ?? 0,
                weeklyPlayCount: listening?.weeklyPlayCount ?? 0,
                weeklyListeningSeconds: Double(listening?.weeklyPlayedMs ?? 0) / 1000,
                weeklyFavoriteArtistName: listening?.weeklyFavoriteArtist,
                weeklyFavoriteArtistPlayCount: listening?.weeklyFavoriteArtistPlays ?? 0),
            dailyListening: listening?.dailyPlays ?? [:])
    }

    static func item(_ track: HomeTrack, description: String = "") -> HomeTrackItem? {
        guard let id = UUID(uuidString: track.id) else { return nil }
        return HomeTrackItem(
            id: id, title: track.title, artist: track.artist, album: track.album,
            durationSeconds: Double(track.durationMs) / 1000, playCount: track.playCount,
            preferenceScore: track.preferenceScore, description: description,
            artworkIdentity: "\(track.id)|\(track.artworkHash ?? "none")")
    }

    static func artistArtworkIdentity(_ artist: ArtistRow) -> String {
        if let hash = artist.artworkHash { return hash }
        return "drawn:\(artist.name):\(artist.placeholderArtwork?.hash ?? "")"
    }

    // MARK: Featured track

    func switchHero() {
        pickHero(excluding: heroID)
    }

    private func pickHero(excluding current: String?) {
        guard let session else { return }
        Task { [weak self] in
            let candidates: [HomeHeroCandidate]
            do {
                candidates = try await session.read { try $0.homeHeroCandidates().value }
            } catch {
                Log.error("[StoreHome] featured candidates unreadable: \(error)", category: .library)
                return
            }
            let weights = Dictionary(candidates.compactMap { candidate in
                UUID(uuidString: candidate.id).map { ($0, candidate.weight) }
            }, uniquingKeysWith: { first, _ in first })
            let pick = WeightedRandomSampler.sample(
                from: Array(weights.keys).sorted { $0.uuidString < $1.uuidString },
                weights: weights,
                exclude: current.flatMap(UUID.init(uuidString:))
            )
            // A library with one cover keeps it when switching.
            self?.setHero(pick?.uuidString ?? current)
        }
    }

    private func setHero(_ id: String?) {
        heroID = id
        heroPickedAt = id == nil ? nil : Date()
        guard let session, let id else {
            hero.stop()
            return
        }
        hero.onValueChanged = { [weak self] in
            // Deleted since it was picked.
            guard let self, case .some(.none) = self.hero.value, self.heroID == id else { return }
            self.pickHero(excluding: id)
        }
        hero.start(session: session, classify: { batch in
            let dependency = ChangeDependency(tracks: [id], collections: [.albums])
            return batch.resources.isEmpty && dependency.invalidation(by: batch) == .none ? .none : .all
        }) { store in
            try store.homeHero(id)
        }
    }

    // MARK: Artwork

    func artwork(_ subject: HomeArtworkSubject, pixelSide: Int) async -> NSImage? {
        guard let session else { return nil }
        switch subject {
        case .album(let id):
            guard let hash = session.collections?.albums.value?.first(where: { $0.id == id })?.artworkHash else { return nil }
            return await image(hash: hash, pixelSide: pixelSide)
        case .artist(let id):
            guard let artist = session.collections?.artists.value?.first(where: { $0.id == id }) else { return nil }
            if let hash = artist.artworkHash { return await image(hash: hash, pixelSide: pixelSide) }
            return await ArtistArtworkGenerator.shared.placeholder(
                artistName: artist.name, cover: artist.placeholderArtwork, pixelSide: pixelSide)
        case .playlist(let id):
            // A playlist without a cover keeps the placeholder until its
            // generated cover arrives (4e).
            guard let hash = session.collections?.playlists.value?.first(where: { $0.id == id.uuidString })?.artworkHash
            else { return nil }
            return await image(hash: hash, pixelSide: pixelSide)
        case .track(let id):
            guard let hash = trackArtworkHash(id.uuidString) else { return nil }
            return await image(hash: hash, pixelSide: pixelSide)
        }
    }

    func heroArtwork(_ id: UUID) -> HomeHeroArtwork? {
        guard case .some(.some(let hero)) = hero.value, hero.track.id == id.uuidString,
              let url = hero.artwork?.url else { return nil }
        return .file(url)
    }

    private func trackArtworkHash(_ id: String) -> String? {
        if let track = listening.value?.ranking.first(where: { $0.id == id }) { return track.artworkHash }
        for tracks in (previews.value ?? [:]).values {
            if let track = tracks.first(where: { $0.id == id }) { return track.artworkHash }
        }
        return nil
    }

    /// The stored thumbnail up to its size; larger covers decode the
    /// original at the size asked.
    private func image(hash: String, pixelSide: Int) async -> NSImage? {
        guard let session, let thumbnails = session.thumbnails else { return nil }
        guard pixelSide > thumbnails.storedPixelSize else {
            return await thumbnails.image(for: hash, pixelSize: pixelSide)
        }
        guard let store = session.playback?.cacheServices.artworkDerivativeStore,
              let url = try? await session.read({ try $0.artworkFileURL(hash: hash) }) else {
            return await thumbnails.image(for: hash)
        }
        let size = CGSize(width: pixelSide, height: pixelSide)
        return await ArtworkLoader.loadImage(
            fileURL: url,
            cacheKey: ArtworkLoader.fileCacheKey(fileURL: url, targetPixelSize: size),
            targetPixelSize: size,
            derivativeStore: store)
    }

    // MARK: Playback

    func playAlbum(_ id: String) {
        play(source: "home-album-\(id)") { store in
            let order = try store.trackOrder(for: .album(id))
            return try store.trackIDs(scope: .album(id), sort: order.sort, ascending: order.ascending, playableOnly: true).value
        } start: { _ in .inOrder(0) }
    }

    func playArtist(_ id: String) {
        play(source: "home-artist-\(id)") { store in
            try store.trackIDs(scope: .artist(id), sort: .title, playableOnly: true).value
        } start: { _ in .shuffled }
    }

    func playPlaylist(_ id: UUID) {
        let playlistID = id.uuidString
        play(source: "home-playlist-\(playlistID)") { store in
            try store.trackIDs(scope: .playlist(playlistID), sort: .custom, playableOnly: true).value
        } start: { _ in .shuffled }
    }

    func playTrack(_ id: UUID, in queue: HomeTrackQueue) {
        let source: String
        let ids: @Sendable (LibraryStore) throws -> [String]
        switch queue {
        case .library:
            source = "home"
            ids = { store in
                let order = try store.trackOrder(for: .all)
                return try store.trackIDs(scope: .all, sort: order.sort, ascending: order.ascending, playableOnly: true).value
            }
        case .ranking(let ranking):
            source = "home"
            let strings = ranking.map(\.uuidString)
            ids = { _ in strings }
        case .playlist(let playlist):
            source = "home-playlist-\(playlist.uuidString)"
            let playlistID = playlist.uuidString
            ids = { store in
                try store.trackIDs(scope: .playlist(playlistID), sort: .custom, playableOnly: true).value
            }
        }
        play(source: source, ids: ids) { tracks in
            tracks.firstIndex { $0.id == id }.map { .track($0) }
        }
    }

    var canPlayNext: Bool { session?.playback?.playbackCoordinator.canInsertTracksAfterCurrent ?? false }

    func playNext(_ id: UUID) {
        guard let session else { return }
        let playback = StoreTrackListPage.Playback.session(session)
        Task {
            do {
                _ = playback.playNext(try await playback.tracks([id.uuidString]))
            } catch {
                Log.error("[StoreHome] play next failed: \(error)", category: .library)
            }
        }
    }

    private func play(
        source: String,
        ids: @escaping @Sendable (LibraryStore) throws -> [String],
        start: @escaping ([Track]) -> StoreTrackListPage.Start?
    ) {
        guard let session else { return }
        let playback = StoreTrackListPage.Playback.session(session)
        Task {
            do {
                let tracks = try await playback.tracks(try await session.read(ids))
                guard !tracks.isEmpty, let start = start(tracks) else { return }
                playback.play(tracks, start, .librarySelection(source))
            } catch {
                Log.error("[StoreHome] play failed (\(source)): \(error)", category: .library)
            }
        }
    }
}

extension HomeActions {
    static func store(_ model: StoreHomeModel, browse: LibraryBrowseModel) -> HomeActions {
        HomeActions(
            open: { [weak browse] destination in
                switch destination {
                case .album(let id): browse?.push(.album(id))
                case .artist(let id): browse?.push(.artist(id))
                case .playlist(let id): browse?.push(.playlist(id.uuidString))
                case .allAlbums: browse?.push(.allAlbums)
                case .allArtists: browse?.push(.allArtists)
                case .allPlaylists: browse?.push(.allPlaylists)
                }
            },
            playAlbum: { [weak model] in model?.playAlbum($0) },
            playArtist: { [weak model] in model?.playArtist($0) },
            playPlaylist: { [weak model] in model?.playPlaylist($0) },
            playTrack: { [weak model] in model?.playTrack($0, in: $1) },
            canPlayNext: { [weak model] in model?.canPlayNext ?? false },
            playNext: { [weak model] in model?.playNext($0) },
            switchHero: { [weak model] in model?.switchHero() },
            artwork: { [weak model] subject, pixelSide in await model?.artwork(subject, pixelSide: pixelSide) },
            heroArtwork: { [weak model] in model?.heroArtwork($0) })
    }
}
