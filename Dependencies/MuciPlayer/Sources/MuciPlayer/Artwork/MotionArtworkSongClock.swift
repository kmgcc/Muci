//
//  MotionArtworkSongClock.swift
//  kmgccc_player
//
//  Keeps a music video in step with the song it belongs to.
//

import Foundation
import MuciModels

/// How far a song and a music video of it are apart.
@MainActor
public protocol MotionOffsetProviding: AnyObject {
    /// nil while unknown, or when they do not match.
    func offset(track: Track, video: URL) -> Double?
}

/// The playing song's audible position and length, installed by the playback
/// session. A video about as long as the song is a music video: it follows
/// the song's timeline instead of looping.
@MainActor
public final class MotionArtworkSongClock {
    public static let shared = MotionArtworkSongClock()

    var source: (() -> (time: Double, duration: Double)?)?
    var localTrack: (() -> Track?)?
    var alignment: (any MotionOffsetProviding)?

    private init() {}

    public var time: Double? { source?()?.time }
    var songDuration: Double? { source?()?.duration }

    public func offset(for resource: MotionArtworkResource) -> Double? {
        guard let track = localTrack?() else { return nil }
        return alignment?.offset(track: track, video: resource.url)
    }

    public func isMusicVideo(duration video: Double) -> Bool {
        guard let song = songDuration else { return false }
        return MotionAudioAligner.isMusicVideo(songDuration: song, videoDuration: video)
    }
}
