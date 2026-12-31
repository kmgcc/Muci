//
//  TrackDetailContent.swift
//  kmgccc_player
//
//  A song's description, or its album's or artist's.
//

import Foundation
import MuciLibraryStore

struct TrackDetailContent {
    let title: String
    let subtitle: String
    let attributionNote: String?
    let text: String
    var source: String = ""
}

enum TrackDetailResolver {
    /// The track's description, else its album's, else its primary
    /// artist's, as the library resolved it.
    static func resolve(for track: Track, description: TrackDescription) -> TrackDetailContent {
        let title = "歌曲详情"
        let subtitle: String
        if !track.title.isEmpty, !track.artist.isEmpty {
            subtitle = "\(track.title) - \(track.artist)"
        } else if !track.title.isEmpty {
            subtitle = track.title
        } else if !track.artist.isEmpty {
            subtitle = track.artist
        } else {
            subtitle = "未知歌曲"
        }
        switch description.origin {
        case .track:
            return TrackDetailContent(title: title, subtitle: subtitle, attributionNote: nil, text: description.text, source: "track")
        case .album(let name):
            return TrackDetailContent(title: title, subtitle: subtitle, attributionNote: "来自 \(name)", text: description.text, source: "album")
        case .artist(let name):
            return TrackDetailContent(title: title, subtitle: subtitle, attributionNote: "来自 \(name)", text: description.text, source: "artist")
        case nil:
            return TrackDetailContent(title: title, subtitle: subtitle, attributionNote: nil, text: "", source: "")
        }
    }
}
