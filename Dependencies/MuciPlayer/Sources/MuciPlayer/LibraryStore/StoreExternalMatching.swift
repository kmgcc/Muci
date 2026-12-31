//
//  StoreExternalMatching.swift
//  kmgccc_player
//
//  External playback matched against a library, by ID and on demand.
//

import Foundation
import MuciLibraryStore
import MuciModels

@MainActor
final class StoreExternalMatching: ExternalLibraryMatching {
    private let store: LibraryStore
    private let libraryRoot: URL

    init(store: LibraryStore, libraryRoot: URL) {
        self.store = store
        self.libraryRoot = libraryRoot
    }

    func revision() async -> String {
        guard let value = try? await store.reading({ try $0.contentRevision() }) else { return "" }
        return "v2-\(value)"
    }

    func candidates(title: String, artist: String) async -> [ExternalPlaybackTrackCandidate] {
        let found = (try? await store.reading { try $0.matchCandidates(title: title, artist: artist) }) ?? []
        return found.compactMap { item in
            UUID(uuidString: item.id).map {
                ExternalPlaybackTrackCandidate(id: $0, title: item.title, artist: item.artist, album: item.album,
                                               duration: Double(item.durationMs) / 1000)
            }
        }
    }

    func track(_ id: UUID) async -> Track? {
        let root = libraryRoot
        return try? await store.reading { try $0.playbackSnapshots([id.uuidString]).value.first.flatMap { StorePlaybackTracks.track($0, libraryRoot: root) } }
    }

    func artwork(of id: UUID) async -> Data? {
        try? await store.reading { try $0.nowPlayingTrack(id.uuidString).value?.artwork.flatMap { try? Data(contentsOf: $0.url) } }
    }

    func lyricsTTML(of id: UUID) async -> String? {
        let text = try? await store.reading { store in
            try store.nowPlayingTrack(id.uuidString).value?.lyrics.first { $0.format == .ttml }?.text
        }
        return LyricsFormatSupport.normalizedTTMLText(text)
    }
}
