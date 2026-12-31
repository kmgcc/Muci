//
//  TrackVersionChoice.swift
//  kmgccc_player
//
//  A song whose version is being chosen.
//

import Foundation

public struct TrackVersionChoice: Identifiable {
    public let id = UUID()
    public let trackID: UUID
    /// Plays the song where it was chosen, when it is not the current one.
    public let start: () -> Void

    public init(trackID: UUID, start: @escaping () -> Void) {
        self.trackID = trackID
        self.start = start
    }
}
