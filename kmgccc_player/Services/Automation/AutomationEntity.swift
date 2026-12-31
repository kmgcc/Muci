import Foundation
import MuciLibraryStore
import MuciPlayer
import PlayerAutomationProtocol

/// The one song, artist, album or playlist a request names.
nonisolated enum AutomationEntity: Sendable {
    case track(TrackRecord)
    case artist(ArtistRecord)
    case album(AlbumRecord)
    case playlist(PlaylistRecord)

    var kind: LibraryRevision.Kind {
        switch self {
        case .track: .track
        case .artist: .artist
        case .album: .album
        case .playlist: .playlist
        }
    }

    /// The database's own ID.
    var key: String {
        switch self {
        case .track(let track): track.id
        case .artist(let artist): artist.id
        case .album(let album): album.id
        case .playlist(let playlist): playlist.id
        }
    }

    private var seq: Int64 {
        switch self {
        case .track(let track): track.revision
        case .artist(let artist): artist.revision
        case .album(let album): album.revision
        case .playlist(let playlist): playlist.revision
        }
    }

    var artwork: (hash: String, ext: String?)? {
        let (hash, ext) = switch self {
        case .track(let track): (track.artworkHash, track.artworkExt)
        case .artist(let artist): (artist.artworkHash, artist.artworkExt)
        case .album(let album): (album.artworkHash, album.artworkExt)
        case .playlist(let playlist): (playlist.artworkHash, playlist.artworkExt)
        }
        return hash.map { ($0, ext) }
    }

    var owner: ResourceOwner {
        switch self {
        case .track(let track): .track(track.id)
        case .artist(let artist): .artist(artist.id)
        case .album(let album): .album(album.id)
        case .playlist(let playlist): .playlist(playlist.id)
        }
    }

    var id: UUID { AutomationLibraryQueries.uuid(key) }
    var revision: LibraryRevision { LibraryRevision(kind, key, seq) }
    var token: String { AutomationRevision.token(seq) }

    var trackID: UUID? { kind == .track ? id : nil }
    var artistID: UUID? { kind == .artist ? id : nil }
    var playlistID: UUID? { kind == .playlist ? id : nil }
    var albumKey: String? { if case .album(let album) = self { album.canonicalKey } else { nil } }
}

extension AutomationCall {
    /// What `trackID`, `artistID`, `albumKey` or `playlistID` names; `nil`
    /// when the request gives none of them.
    func entity(tracks: Bool = true) async throws -> AutomationEntity? {
        let track = tracks ? try parameters.uuid("trackID") : nil, artist = try parameters.uuid("artistID"), playlist = try parameters.uuid("playlistID")
        let album = try parameters.string("albumKey")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let count = [track != nil, artist != nil, album != nil, playlist != nil].count { $0 }
        guard count > 0 else { return nil }
        guard count == 1 else { throw AutomationParameterError.missing("exactly one of \(tracks ? "trackID, " : "")artistID, albumKey or playlistID") }
        if let track { return .track(try await record(track)) }
        if let playlist { return .playlist(try await self.playlist(playlist)) }
        if let artist {
            guard let record = try await session.read({ try $0.artistRecords([artist.uuidString]).value.first }) else { throw AutomationParameterError.missingResource("artistID") }
            return .artist(record)
        }
        guard let album, !album.isEmpty else { throw AutomationParameterError.invalidValue("albumKey") }
        let record = try await session.read { store in try store.albumID(canonicalKey: album).flatMap { try store.albumRecords([$0]).value.first } }
        guard let record else { throw AutomationParameterError.missingResource("albumKey") }
        return .album(record)
    }
}
