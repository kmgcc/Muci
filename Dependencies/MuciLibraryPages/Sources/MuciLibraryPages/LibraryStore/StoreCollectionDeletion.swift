//
//  StoreCollectionDeletion.swift
//  kmgccc_player
//
//  Deleting an album or artist deletes its songs. Home, the sidebar and
//  the All Albums and All Artists pages ask the same question first.
//

import MuciLibraryStore
import MuciPlayer
import SwiftUI

public struct StoreCollectionDeletion: Identifiable {
    public enum Kind { case album, artist }

    public let kind: Kind
    public let id: String
    public let name: String
    public let trackCount: Int

    public nonisolated init(kind: Kind, id: String, name: String, trackCount: Int) {
        self.kind = kind
        self.id = id
        self.name = name
        self.trackCount = trackCount
    }

    var title: String {
        NSLocalizedString(kind == .album ? "sidebar.delete_album_confirm_title" : "sidebar.delete_artist_confirm_title", comment: "")
    }

    var actionTitle: String {
        NSLocalizedString(kind == .album ? "sidebar.delete_album" : "sidebar.delete_artist", comment: "")
    }

    func message(_ files: DeletedSongFiles?) -> String {
        String(format: NSLocalizedString(
            kind == .album ? "sidebar.delete_album_confirm_message" : "sidebar.delete_artist_confirm_message", comment: ""), name, trackCount) + (files?.consequence ?? "")
    }
}

extension View {
    public func collectionDeletionConfirmation(_ item: Binding<StoreCollectionDeletion?>, session: StoreLibrarySession?,
                                        uiState: UIStateViewModel) -> some View {
        alert(
            item.wrappedValue?.title ?? "",
            isPresented: Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } }),
            presenting: item.wrappedValue
        ) { request in
            Button(request.actionTitle, role: .destructive) {
                item.wrappedValue = nil
                guard let session else { return }
                let writes = StoreLibraryWrites(session: session, uiState: uiState)
                Task {
                    switch request.kind {
                    case .album: await writes.deleteAlbum(request.id)
                    case .artist: await writes.deleteArtist(request.id)
                    }
                }
            }
            Button(NSLocalizedString("edit.track.cancel", comment: ""), role: .cancel) { item.wrappedValue = nil }
        } message: { request in
            Text(request.message(session?.deletedSongFiles { store in
                switch request.kind {
                case .album: try store.trackIDs(albums: [request.id])
                case .artist: try store.trackIDs(artists: [request.id])
                }
            }))
        }
    }
}
