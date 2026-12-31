//
//  TrackVersionChoice.swift
//  kmgccc_player
//
//  A song whose version is being chosen.
//

import Foundation

struct TrackVersionChoice: Identifiable {
    let id = UUID()
    let trackID: UUID
    /// Plays the song where it was chosen, when it is not the current one.
    let start: () -> Void
}
