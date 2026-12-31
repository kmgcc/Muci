//
//  TrackMetadataLookup.swift
//  kmgccc_player
//
//  QQ Music lookups behind the track editors' "查找元数据": the candidate
//  list and one song's detail.
//

import Foundation
import MuciFoundation
import MuciPlayer

@MainActor
public enum TrackMetadataLookup {
    /// Candidates across the title, artist and album variants, best first.
    public static func candidates(title: String, artist: String, album: String, duration: Double?) async -> [QQMusicArtworkCandidate] {
        let seconds = duration.flatMap { $0.isFinite && $0 > 0 ? Int($0.rounded()) : nil }
        var candidates: [QQMusicArtworkCandidate] = []
        for variant in ManualMusicSearch.queries(title: title, artist: artist, album: album) {
            guard !Task.isCancelled else { return [] }
            do {
                candidates += try await QQMusicHelperProcess.shared.searchTrackArtwork(
                    title: variant.title, artist: variant.artist, album: variant.album, duration: seconds, limit: 10)
            } catch {
                Log.warning("[MetadataDetail] search metadata candidates failed title=\(title) reason=\(error)", category: .library)
                break
            }
        }
        guard !Task.isCancelled else { return [] }
        return ManualMusicSearch.sortMetadataCandidates(candidates, title: title, artist: artist, album: album)
    }

    /// The detail of `songMid`, or of the best match when it is nil.
    public static func detail(songMid: String?, title: String, artist: String, album: String, duration: Double?) async -> TrackMetadataDetail? {
        let seconds = duration.flatMap { $0.isFinite && $0 > 0 ? Int($0.rounded()) : nil }
        do {
            return try await MetadataDetailCoordinator.shared.fetchTrackDetail(
                title: title, artist: artist, album: album, songMid: songMid, duration: seconds)
        } catch {
            Log.warning("[MetadataDetail] track detail failed title=\(title) mid=\(songMid ?? "") reason=\(error)", category: .library)
            return nil
        }
    }
}
