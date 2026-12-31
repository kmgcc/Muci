//
//  TrackDetailContent.swift
//  kmgccc_player
//
//  A song's description, or its album's or artist's.
//

import Foundation
import MuciLibraryStore
import MuciModels

public struct TrackDetailContent {
    public let title: String
    public let subtitle: String
    public let attributionNote: String?
    public let text: String
    public var source: String = ""

    public nonisolated init(
        title: String,
        subtitle: String,
        attributionNote: String?,
        text: String,
        source: String = ""
    ) {
        self.title = title
        self.subtitle = subtitle
        self.attributionNote = attributionNote
        self.text = text
        self.source = source
    }
}

public enum TrackDetailResolver {
    /// The track's description, else its album's, else its primary
    /// artist's, as the library resolved it.
    public static func resolve(for track: Track, description: TrackDescription) -> TrackDetailContent {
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
