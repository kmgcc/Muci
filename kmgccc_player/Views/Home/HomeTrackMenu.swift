//
//  HomeTrackMenu.swift
//  kmgccc_player
//
//  A Home track's menu and drag.
//

import MuciPlayer
import SwiftUI

/// A Home track's context menu.
struct HomeTrackMenu: View {
    let id: UUID
    let play: () -> Void
    @Environment(\.homeActions) private var actions

    var body: some View {
        if let trackMenu = actions.trackMenu {
            trackMenu(id, play)
        } else {
            Button(action: play) {
                Label("播放", systemImage: "play.fill")
            }
            if actions.canPlayNext() {
                Button { actions.playNext(id) } label: {
                    Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
                }
            }
        }
    }
}

extension View {
    /// Drags the track where the library supports it.
    @ViewBuilder
    func homeTrackDrag(id: UUID, title: String, actions: HomeActions) -> some View {
        if let payload = actions.trackDragPayload {
            libraryTrackDrag(title: title) { payload(id) }
        } else {
            self
        }
    }
}
