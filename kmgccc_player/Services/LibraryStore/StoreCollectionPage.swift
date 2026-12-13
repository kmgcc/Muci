//
//  StoreCollectionPage.swift
//  kmgccc_player
//
//  A page of selectable rows that is not a track list, for the toolbar:
//  All Playlists, All Albums, All Artists (selected rows move together
//  when dragged; the drop saves the list's custom order) and the folders
//  page (selected songs drag together). v1 `PlaylistPageController`'s
//  collection part.
//

import Foundation
import Observation

@MainActor
@Observable
final class StoreCollectionPage {
    let selection: BrowseSelection
    let multiselect = TrackListMultiselect()
    var itemCount = 0

    init(selection: BrowseSelection) {
        self.selection = selection
    }
}
