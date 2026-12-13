//
//  StoreLibraryWrites.swift
//  kmgccc_player
//
//  The window's library writes on a v2 session (phase 4b): playlists,
//  drops, custom orders. Each is one store command; the pages follow the
//  change batch it publishes, so nothing here refreshes a view. A failure
//  is logged and shown as a sidebar notice.
//

import Foundation
import MuciLibraryStore

@MainActor
final class StoreLibraryWrites {
    private weak var session: StoreLibrarySession?
    private weak var uiState: UIStateViewModel?

    init(session: StoreLibrarySession, uiState: UIStateViewModel?) {
        self.session = session
        self.uiState = uiState
    }

    // MARK: Playlists

    /// Creates a playlist and opens it (v1). `name` nil numbers a new one.
    @discardableResult
    func createPlaylist(name: String? = nil, description: String? = nil, adding ids: [UUID] = [],
                        opens: Bool = true) async -> String? {
        guard let session else { return nil }
        let name = name ?? Self.newPlaylistName(count: session.collections?.playlists.value?.count ?? 0)
        let trackIDs = ids.map(\.uuidString)
        let id = await attempt("未能新建播放列表") {
            try await session.write { try await $0.createPlaylist(name: name, description: description, trackIDs: trackIDs) }
        }
        if let id, opens {
            if uiState?.contentMode != .library { uiState?.contentMode = .library }
            session.browse?.select(.playlist(id))
        }
        return id
    }

    /// v1 `createNewPlaylist`: "播放列表 N", N one past the count.
    nonisolated static func newPlaylistName(count: Int) -> String {
        String(format: NSLocalizedString("library.new_playlist_name", comment: ""), count + 1)
    }

    func updatePlaylist(_ id: String, name: String, description: String?) async -> Bool {
        guard let session else { return false }
        let description = description?.trimmingCharacters(in: .whitespacesAndNewlines)
        return await attempt("未能保存播放列表") {
            _ = try await session.write {
                try await $0.updatePlaylist(id, name: name, description: .some(description?.isEmpty == true ? nil : description))
            }
            return true
        } ?? false
    }

    /// The listener's own cover for a playlist (the header's import).
    func setPlaylistArtwork(_ id: String, pngData: Data) async {
        guard let session else { return }
        _ = await attempt("未能保存播放列表封面") {
            let hash = try await session.read { try $0.storeArtwork(data: pngData, ext: "png") }
            _ = try await session.write { try await $0.setArtwork(.playlist(id), hash: hash, source: .user(at: LibraryStore.nowMs())) }
        }
    }

    /// Removes the playlist, never its tracks. Its page closes (v1).
    func deletePlaylist(_ id: String) async {
        guard let session else { return }
        let done = await attempt("未能删除播放列表") {
            _ = try await session.write { try await $0.deletePlaylist(id) }
            return true
        }
        guard done == true, let browse = session.browse, browse.selection == .playlist(id) else { return }
        browse.select(.allSongs)
    }

    func add(_ ids: [UUID], to playlist: LibraryTrackActions.PlaylistEntry) async {
        guard let session, !ids.isEmpty else { return }
        let trackIDs = ids.map(\.uuidString)
        _ = await attempt("未能添加到播放列表") {
            try await session.write { try await $0.addTracks(trackIDs, toPlaylist: playlist.id) }
        }
    }

    /// v1: a new numbered playlist with these tracks, opened.
    func addToNewPlaylist(_ ids: [UUID]) async {
        await createPlaylist(adding: ids)
    }

    func remove(_ ids: [UUID], from playlistID: String) async {
        guard let session, !ids.isEmpty else { return }
        let trackIDs = ids.map(\.uuidString)
        _ = await attempt("未能从播放列表移除") {
            try await session.write { try await $0.removeFromPlaylist(playlistID, trackIDs: trackIDs) }
        }
    }

    // MARK: Orders

    /// A drag on All Playlists, All Albums or All Artists: these IDs, every
    /// one of the list's, become its custom order and the list switches to
    /// it (v1 `commitManualCollectionOrder`).
    func saveCollectionOrder(_ ids: [String], for selection: BrowseSelection) async {
        guard let session, !ids.isEmpty else { return }
        let scope: OrderScope
        switch selection {
        case .allPlaylists: scope = .allPlaylists
        case .allAlbums: scope = .allAlbums
        case .allArtists: scope = .allArtists
        default: return
        }
        let saved = await attempt("未能保存排列顺序") {
            _ = try await session.write { try await $0.setCustomOrder(scope, itemIDs: ids, activate: true) }
            return true
        }
        guard saved == true else { return }
        session.browse?.adoptCustomCollectionOrder(selection)
    }

    /// A drag in a track list: these IDs, every one of the list's, become
    /// its custom order and the list switches to it (v1
    /// `commitManualTrackOrder`). All Songs has no custom order.
    func saveCustomOrder(_ ids: [String], for selection: BrowseSelection) async {
        guard let session, !ids.isEmpty else { return }
        let saved: Bool?
        switch selection {
        case .playlist(let id):
            saved = await attempt("未能保存歌曲顺序") {
                _ = try await session.write { try await $0.reorderPlaylist(id, trackIDs: ids, activate: true) }
                return true
            }
        case .album(let id), .artist(let id):
            let scope: OrderScope = if case .album = selection { .album(id) } else { .artist(id) }
            saved = await attempt("未能保存歌曲顺序") {
                _ = try await session.write { try await $0.setCustomOrder(scope, itemIDs: ids, activate: true) }
                return true
            }
        default:
            return
        }
        guard saved == true, let browse = session.browse, browse.selection == selection else { return }
        browse.adoptCustomTrackOrder()
    }

    // MARK: Drops

    /// A track drop (v1 `LibraryTrackDropActions`): play now, add to a
    /// playlist, or move to an album or artist.
    func drop(_ payload: LibraryTrackDragPayload, on target: LibraryTrackDropTarget, sessionID: UUID) async -> Bool {
        guard payload.sessionID == sessionID, let session, !payload.trackIDs.isEmpty else { return false }
        let ids = payload.trackIDs.map(\.uuidString)
        if target == .playNow {
            guard let playback = session.playback,
                  let tracks = try? await playback.tracks(ids, session: session),
                  playback.playbackCoordinator.playDroppedTracks(tracks) > 0 else {
                uiState?.showSidebarNotice("没有可播放的歌曲", style: .warning)
                return false
            }
            return true
        }
        let outcome = await attempt("未能完成拖放操作") { () -> AssignmentOutcome in
            switch target {
            case .playlist(let id): try await session.write { try await $0.addTracks(ids, toPlaylist: id) }
            case .album(let id): try await session.write { try await $0.assignTracks(ids, toAlbum: id) }
            case .artist(let id): try await session.write { try await $0.assignTracks(ids, toArtist: id) }
            case .playNow: AssignmentOutcome()
            }
        }
        guard let outcome else { return false }
        if outcome.missing > 0 {
            uiState?.showSidebarNotice("\(outcome.missing) 首歌曲已不在资料库中", style: .warning)
            return outcome.changed > 0
        }
        if case .playlist = target {
            uiState?.showSidebarNotice(outcome.changed > 0 ? "已添加 \(outcome.changed) 首歌曲" : "歌曲已在播放列表中")
        } else {
            uiState?.showSidebarNotice(outcome.changed > 0 ? "已更新 \(outcome.changed) 首歌曲" : "歌曲归属未变")
        }
        return true
    }

    // MARK: Failures

    /// Runs a write; a failure is logged and shown, and returns nil.
    func attempt<T>(_ notice: String, _ body: () async throws -> T) async -> T? {
        do {
            return try await body()
        } catch {
            Log.error("[StoreWrites] \(notice): \(error)", category: .library)
            uiState?.showSidebarNotice(notice, style: .warning)
            return nil
        }
    }
}
