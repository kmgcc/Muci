//
//  PlaybackCommand.swift
//  kmgccc_player
//
//  What the keyboard, the menus and the system ask of the player.
//

import Foundation

public enum AppPlaybackCommand: Sendable {
    case play
    case pause
    case playPause
    case next
    case previous
    case seekRelative(TimeInterval)
    case seekTo(TimeInterval)
}

public nonisolated enum CrashPlaybackCommand: String, Sendable {
    case playPause = "play_pause"
    case pause
    case resume
    case stop
    case next
    case previous
    case seek
    case playQueue = "play_queue"
    case playTrack = "play_track"
    case playTrackFromQueue = "play_track_from_queue"
}
