//
//  StoreDetailHeader.swift
//  kmgccc_player
//
//  What the header of a playlist, album or artist page shows (design §8.1 C),
//  worded as v1 words it. The header follows its entry live: renames,
//  metadata, covers and song counts.
//

import AppKit
import MuciLibraryStore

struct StoreDetailHeader: Sendable, Equatable {
    enum Kind: Sendable, Equatable { case playlist, album, artist }

    var kind: Kind
    var title: String
    var subtitle: String
    /// Album pages: the album artist's page, which the subtitle opens.
    var subtitleArtists: [ArtistCredit] = []
    /// Shown on one line, three spaces apart.
    var metadata: [String]
    var description: String
    var artwork: ArtworkFile?
    /// Artists without a cover: the track cover their drawn one takes its colours from.
    var placeholderArtwork: ArtworkFile?
    /// Albums with motion artwork loop it over the cover.
    var motion: MotionFile?
    /// Playlists: there are songs to draw a cover from.
    var hasTracks = false
    /// Playlists that belong to a server.
    var server: PlaylistServer?

    nonisolated static func playlist(_ detail: PlaylistDetail) -> Self {
        let duration = durationText(Double(detail.durationMs) / 1000)
        return Self(kind: .playlist, title: detail.name, subtitle: "\(detail.trackCount) 首歌曲",
                    metadata: [duration, detail.server?.name ?? ""].filter { !$0.isEmpty },
                    description: trimmed(detail.description), artwork: detail.artwork, placeholderArtwork: nil,
                    hasTracks: detail.trackCount > 0, server: detail.server)
    }

    nonisolated static func album(_ detail: AlbumDetail) -> Self {
        var metadata: [String] = []
        if let year = detail.year { metadata.append(String(year)) }
        if !detail.albumType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            metadata.append(detail.albumType)
        }
        metadata.append(contentsOf: detail.genres.prefix(3))
        metadata.append("\(detail.trackCount) 首歌曲")
        return Self(kind: .album, title: detail.title, subtitle: detail.artist,
                    subtitleArtists: detail.artist.isEmpty ? [] : detail.artists,
                    metadata: metadata, description: trimmed(detail.description),
                    artwork: detail.artwork, placeholderArtwork: nil, motion: detail.motion)
    }

    nonisolated static func artist(_ detail: ArtistDetail) -> Self {
        var metadata = Array(detail.genres.prefix(3))
        for part in [detail.region, detail.foreignName] where !part.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            metadata.append(part)
        }
        return Self(kind: .artist, title: detail.name,
                    subtitle: "\(detail.trackCount) 首歌曲，\(detail.albumCount) 张专辑",
                    metadata: metadata, description: trimmed(detail.description),
                    artwork: detail.artwork, placeholderArtwork: detail.placeholderArtwork)
    }

    var readerTitle: String {
        switch kind {
        case .playlist: "歌单详情"
        case .album: "专辑详情"
        case .artist: "艺人详情"
        }
    }

    var readerSystemImage: String {
        switch kind {
        case .playlist: "music.note.list"
        case .album: "opticaldisc"
        case .artist: "person.crop.circle"
        }
    }

    /// The description reader's line under its title.
    var readerSubtitle: String {
        kind == .album && !subtitle.isEmpty ? "\(title) - \(subtitle)" : title
    }

    /// v1's header length: m:ss, or h:mm:ss from an hour.
    nonisolated static func durationText(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "" }
        let total = Int(seconds.rounded(.down))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    private nonisolated static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension LiveQueryModel where Value == StoreDetailHeader? {
    /// Follows the header of `selection` (a playlist, album or artist page).
    func start(session: StoreLibrarySession, selection: BrowseSelection) {
        // Covers fall back to a track's, so any artwork change may show here.
        switch selection {
        case .playlist(let id):
            let dependency = ChangeDependency(membership: .playlist(id), collections: [.playlists])
            start(session: session, classify: { batch in
                batch.resources.isEmpty ? dependency.invalidation(by: batch) : .all
            }) { store in
                let detail = try store.playlistDetail(id)
                return Snapshot(value: detail.value.map(StoreDetailHeader.playlist), seq: detail.seq)
            }
        case .album(let id):
            let dependency = ChangeDependency(collections: [.albums, .artists])
            start(session: session, classify: { batch in
                batch.resources.isEmpty ? dependency.invalidation(by: batch) : .all
            }) { store in
                let detail = try store.albumDetail(id)
                return Snapshot(value: detail.value.map(StoreDetailHeader.album), seq: detail.seq)
            }
        case .artist(let id):
            let dependency = ChangeDependency(collections: [.artists])
            start(session: session, classify: { batch in
                batch.resources.isEmpty ? dependency.invalidation(by: batch) : .all
            }) { store in
                let detail = try store.artistDetail(id)
                return Snapshot(value: detail.value.map(StoreDetailHeader.artist), seq: detail.seq)
            }
        default:
            stop()
        }
    }
}

extension ArtistArtworkGenerator {
    /// The drawn cover of an artist without one: its name over colours
    /// from `cover`, or from the name alone.
    func placeholder(artistName: String, cover: ArtworkFile?, pixelSide: Int) async -> NSImage? {
        let sources = cover.map { [ArtistArtworkTrackSource(orderKey: $0.hash, artworkData: nil, artworkURL: $0.url)] } ?? []
        return await generateArtwork(artistName: artistName, trackSources: sources, pixelSide: pixelSide)
    }
}
