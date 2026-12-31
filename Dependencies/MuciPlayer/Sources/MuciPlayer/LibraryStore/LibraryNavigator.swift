//
//  LibraryNavigator.swift
//  kmgccc_player
//
//  "Show Artist" and "Show Album" from any menu, skin or header: opens the
//  page, or asks which one when there are several.
//

import Foundation
import MuciInterface
import MuciLibraryStore

@MainActor
public struct LibraryNavigator {
    public let session: StoreLibrarySession
    public let uiState: UIStateViewModel

    public init(session: StoreLibrarySession, uiState: UIStateViewModel) {
        self.session = session
        self.uiState = uiState
    }

    public struct Place: Equatable {
        let page: BrowseSelection
        let name: String
        /// Tells places of the same name apart.
        var detail = ""
    }

    public func showArtist(ofTrack id: UUID) {
        let id = id.uuidString
        Task {
            guard let artists = try? await session.read({ try $0.trackArtists(id) }) else { return }
            showArtist(among: artists)
        }
    }

    public func showAlbum(ofTrack id: UUID) {
        let id = id.uuidString
        Task {
            guard let albums = try? await session.read({ try $0.albumsHoldingSong(id) }) else { return }
            open(albums.map { Place(page: .album($0.id), name: $0.title, detail: $0.artist) }, title: "选择专辑")
        }
    }

    /// Also for the artists an album's header names.
    public func showArtist(among artists: [ArtistCredit]) {
        open(artists.map { Place(page: .artist($0.artistID), name: $0.name) }, title: "选择艺人")
    }

    private func open(_ places: [Place], title: String) {
        // The page on screen is no place to go to.
        let shown = uiState.contentMode == .library ? session.browse?.selection : nil
        let places = Self.choices(places, leaving: shown)
        guard let first = places.first else { return }
        guard places.count > 1 else { return open(first) }
        uiState.libraryPlaceChoice = LibraryPlaceChoice(title: title, labels: Self.labels(places)) { open(places[$0]) }
    }

    private func open(_ place: Place) {
        guard let browse = session.browse else { return }
        if uiState.contentMode != .library { uiState.contentMode = .library }
        browse.push(place.page)
    }

    /// Where the listener can go from the page `shown`.
    static func choices(_ places: [Place], leaving shown: BrowseSelection?) -> [Place] {
        let others = places.filter { $0.page != shown }
        return others.isEmpty ? places : others
    }

    static func labels(_ places: [Place]) -> [String] {
        let names = Dictionary(grouping: places, by: \.name)
        return places.map { place in
            names[place.name]!.count > 1 && !place.detail.isEmpty ? "\(place.name)（\(place.detail)）" : place.name
        }
    }
}
