//
//  PlaybackSource.swift
//  myPlayer2
//
//  Identifies the active playback provider.
//

import Foundation

public enum PlaybackSource: String, CaseIterable, Codable, Identifiable, Sendable {
    case local
    case appleMusic
    case systemNowPlaying

    public var id: String { rawValue }

    /// Another App plays the song. Songs from a server are played by Muci and
    /// are not external.
    public var isExternal: Bool {
        self != .local
    }

    /// Muci keeps the queue and its order; otherwise the other App does.
    public var usesMuciQueue: Bool {
        self == .local
    }

    public var supportsExternalAudioCapture: Bool {
        switch self {
        case .local:
            return false
        case .appleMusic, .systemNowPlaying:
            return true
        }
    }

    public var localizedTitleKey: String {
        switch self {
        case .local:
            return "playback.source.local"
        case .appleMusic:
            return "playback.source.apple_music"
        case .systemNowPlaying:
            return "playback.source.system_now_playing"
        }
    }

    public var notPlayingTitleKey: String {
        switch self {
        case .local:
            return "mini.not_playing"
        case .appleMusic:
            return "apple_music.not_playing"
        case .systemNowPlaying:
            return "system_now_playing.not_playing"
        }
    }

    public var disconnectedTitleKey: String {
        switch self {
        case .local:
            return "mini.not_playing"
        case .appleMusic:
            return "apple_music.not_running"
        case .systemNowPlaying:
            return "system_now_playing.disconnected"
        }
    }
}
