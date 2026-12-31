//
//  StoreCollectionPage.swift
//  kmgccc_player
//
//  A page of selectable rows that is not a track list, for the toolbar:
//  All Playlists, All Albums, All Artists (selected rows move together
//  when dragged; the drop saves the list's custom order) and the folders
//  page (selected songs drag together).
//

import Foundation
import Observation

@MainActor
@Observable
public final class StoreCollectionPage {
    public let selection: BrowseSelection
    public let multiselect = TrackListMultiselect()
    public var itemCount = 0

    public init(selection: BrowseSelection) {
        self.selection = selection
    }
}
