//
//  PlaybackNotifications.swift
//  kmgccc_player
//
//  What playback and its settings tell the rest of the App.
//

import Foundation

extension Notification.Name {
    public nonisolated static let playbackTrackDidChange = Notification.Name("kmgccc_player.playbackTrackDidChange")
    public nonisolated static let playbackModeChanged = Notification.Name("kmgccc_player.playbackModeChanged")
    public nonisolated static let dockProgressVisibilityChanged = Notification.Name("kmgccc_player.dockProgressVisibilityChanged")
}
