//
//  ExternalLibraryMatching.swift
//  kmgccc_player
//
//  The open library as external playback sees it: when Music or another
//  player plays a song the library has, its cover, lyrics and offset come
//  from the library (design §8.2 K).
//

import Foundation
import MuciModels

@MainActor
protocol ExternalLibraryMatching: AnyObject {
    /// Changes with the library's songs; a saved match lasts as long.
    func revision() async -> String
    func candidates(title: String, artist: String) async -> [ExternalPlaybackTrackCandidate]
    func track(_ id: UUID) async -> Track?
    func artwork(of id: UUID) async -> Data?
    func lyricsTTML(of id: UUID) async -> String?
}
