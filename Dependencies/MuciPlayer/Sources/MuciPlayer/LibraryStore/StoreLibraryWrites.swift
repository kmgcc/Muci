//
//  StoreLibraryWrites.swift
//  kmgccc_player
//
//  The window's library writes on a v2 session: playlists, drops, custom
//  orders, deleting songs. Each is one store command; the pages follow the
//  change batch it publishes, so nothing here refreshes a view. A failure
//  is logged and shown as a sidebar notice.
//

import Foundation
import MuciAudio
import MuciFoundation
import MuciLibraryStore
import MuciModels

@MainActor
public final class StoreLibraryWrites {
    private weak var session: StoreLibrarySession?
    private weak var uiState: UIStateViewModel?

    public init(session: StoreLibrarySession, uiState: UIStateViewModel?) {
        self.session = session
        self.uiState = uiState
    }

    // MARK: Playlists

    /// Creates a playlist and opens it. `name` nil numbers a new one;
    /// `server` keeps it there.
    @discardableResult
    public func createPlaylist(name: String? = nil, description: String? = nil, adding ids: [UUID] = [],
                        server: String? = nil, opens: Bool = true) async -> String? {
        guard let session else { return nil }
        let name = name ?? Self.newPlaylistName(count: session.collections?.playlists.value?.count ?? 0)
        let trackIDs = ids.map(\.uuidString)
        let id = await attempt("未能新建播放列表") {
            try await session.write { try await $0.createPlaylist(name: name, description: description, trackIDs: trackIDs, server: server) }
        }
        if let id, opens {
            if uiState?.contentMode != .library { uiState?.contentMode = .library }
            session.browse?.push(.playlist(id))
        }
        return id
    }

    /// v1 `createNewPlaylist`: "播放列表 N", N one past the count.
    nonisolated static func newPlaylistName(count: Int) -> String {
        String(format: NSLocalizedString("library.new_playlist_name", comment: ""), count + 1)
    }

    public func updatePlaylist(_ id: String, name: String, description: String?) async -> Bool {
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
    public func setPlaylistArtwork(_ id: String, pngData: Data) async {
        guard let session else { return }
        _ = await attempt("未能保存播放列表封面") {
            let hash = try await session.read { try $0.storeArtwork(data: pngData, ext: "png") }
            _ = try await session.write { try await $0.setArtwork(.playlist(id), hash: hash, source: .user(at: LibraryStore.nowMs())) }
        }
    }

    /// Removes the playlist, never its tracks. Its page closes.
    public func deletePlaylist(_ id: String) async {
        guard let session else { return }
        let done = await attempt("未能删除播放列表") {
            _ = try await session.write { try await $0.deletePlaylist(id) }
            return true
        }
        if done == true { session.browse?.forget([.playlist(id)]) }
    }

    public func add(_ ids: [UUID], to playlist: LibraryTrackActions.PlaylistEntry) async {
        guard let session, !ids.isEmpty else { return }
        let trackIDs = ids.map(\.uuidString)
        let outcome = await attempt("未能添加到播放列表") {
            try await session.write { try await $0.addTracks(trackIDs, toPlaylist: playlist.id) }
        }
        if let outcome { noteElsewhere(outcome) }
    }

    /// Songs a server's playlist cannot hold.
    @discardableResult
    private func noteElsewhere(_ outcome: AssignmentOutcome) -> Bool {
        guard outcome.elsewhere > 0 else { return false }
        uiState?.showSidebarNotice("\(outcome.elsewhere) 首歌曲没有添加，播放列表所在的服务器没有这些歌曲", style: .warning)
        return true
    }

    /// A new numbered playlist with these tracks, opened.
    public func addToNewPlaylist(_ ids: [UUID]) async {
        await createPlaylist(adding: ids)
    }

    public func remove(_ ids: [UUID], from playlistID: String) async {
        guard let session, !ids.isEmpty else { return }
        let trackIDs = ids.map(\.uuidString)
        _ = await attempt("未能从播放列表移除") {
            try await session.write { try await $0.removeFromPlaylist(playlistID, trackIDs: trackIDs) }
        }
    }

    // MARK: Orders

    /// A drag on All Playlists, All Albums or All Artists: these IDs, every
    /// one of the list's, become its custom order and the list switches to
    /// it, in the direction it has.
    @discardableResult
    public func saveCollectionOrder(_ ids: [String], for selection: BrowseSelection) async -> Bool {
        guard let session, !ids.isEmpty else { return false }
        let scope: OrderScope
        switch selection {
        case .allPlaylists: scope = .allPlaylists
        case .allAlbums: scope = .allAlbums
        case .allArtists: scope = .allArtists
        default: return false
        }
        let browse = session.browse, ascending = browse?.isAscending(selection) ?? true
        await browse?.finishSaving()
        let saved = await attempt("未能保存排列顺序") {
            _ = try await session.write { try await $0.setCustomOrder(scope, itemIDs: ids, ascending: ascending) }
            return true
        }
        guard saved == true else { return false }
        browse?.adoptCustomOrder(ascending: ascending, for: selection)
        return true
    }

    /// A drag in a track list: these IDs, every one of the list's, become
    /// its custom order and the list switches to it (v1
    /// `commitManualTrackOrder`). All Songs has no custom order.
    @discardableResult
    public func saveCustomOrder(_ ids: [String], for selection: BrowseSelection) async -> Bool {
        guard let session, !ids.isEmpty else { return false }
        let browse = session.browse, ascending = browse?.isAscending(selection) ?? true
        await browse?.finishSaving()
        let saved: Bool?
        switch selection {
        case .playlist(let id):
            saved = await attempt("未能保存歌曲顺序") {
                _ = try await session.write { try await $0.reorderPlaylist(id, trackIDs: ids, ascending: ascending) }
                return true
            }
        case .album(let id), .artist(let id):
            let scope: OrderScope = if case .album = selection { .album(id) } else { .artist(id) }
            saved = await attempt("未能保存歌曲顺序") {
                _ = try await session.write { try await $0.setCustomOrder(scope, itemIDs: ids, ascending: ascending) }
                return true
            }
        default:
            return false
        }
        guard saved == true else { return false }
        browse?.adoptCustomOrder(ascending: ascending, for: selection)
        return true
    }

    // MARK: Source bindings

    public func bind(_ source: String, folder: String = "", to playlist: String) async {
        guard let session else { return }
        _ = await attempt("未能绑定播放列表") {
            try await session.write { try await $0.bindPlaylist(playlist, toSource: source, folder: folder) }
        }
    }

    public func unbind(_ binding: String, keepingTracks: Bool = false) async {
        guard let session else { return }
        _ = await attempt("未能解除播放列表关系") {
            try await session.write { try await $0.unbindPlaylist(binding, keepingTracks: keepingTracks) }
        }
    }

    // MARK: Deleting songs (design §10.5)

    /// Takes songs out of the library. Managed files go with them; in-place
    /// files stay or move to the Trash, as the library is set.
    public func deleteTracks(_ ids: [UUID]) async {
        await delete { _ in ids.map(\.uuidString) }
        await leavePage(ofEmpty: [])
    }

    /// Deleting an album or artist deletes its songs; its page closes.
    public func deleteAlbum(_ id: String) async {
        await delete { try $0.trackIDs(albums: [id]) }
        var pages: [BrowseSelection] = [.album(id)]
        if case .artist(let artist)? = session?.browse?.selection { pages.append(.artist(artist)) }
        await leavePage(ofEmpty: pages)
    }

    public func deleteArtist(_ id: String) async {
        await delete { try $0.trackIDs(artists: [id]) }
        var pages: [BrowseSelection] = [.artist(id)]
        if case .album(let album)? = session?.browse?.selection { pages.append(.album(album)) }
        await leavePage(ofEmpty: pages)
    }

    /// Pages gone through that the deletion emptied leave the history too.
    private func leavePage(ofEmpty pages: [BrowseSelection]) async {
        await session?.leaveEmptyPages(including: pages)
    }

    private func delete(_ choose: @escaping @Sendable (LibraryStore) throws -> [String]) async {
        guard let session else { return }
        _ = await attempt("未能删除歌曲") {
            let ids = try await session.read(choose)
            guard !ids.isEmpty else { return }
            try await self.delete(ids, in: session)
        }
    }

    private func delete(_ ids: [String], in session: StoreLibrarySession) async throws {
        let plan = session.isManaged ? DeletionPlan(tracks: Set(ids)) : try await plan(deleting: ids, in: session)
        if plan.unreachable > 0 {
            uiState?.showSidebarNotice("\(plan.unreachable) 首歌曲没有删除，无法将原文件移到废纸篓", style: .warning)
        }
        guard !plan.tracks.isEmpty else { return }
        _ = try await session.write { try await $0.removeTracks(Array(plan.tracks), trash: plan.trash) }
        for file in plan.extracted {
            do { try FileManager.default.removeItem(at: file) } catch {
                Log.warning("[StoreWrites] extracted audio kept: \(error.localizedDescription)", category: .library)
            }
        }
        let result = await session.carryOutFileOperations()
        if !plan.trash.isEmpty, result.map({ !$0.failed.isEmpty || !$0.conflicts.isEmpty }) ?? true {
            uiState?.showSidebarNotice("歌曲已删除，但有原文件没能移到废纸篓", style: .warning)
        }
    }

    private struct DeletionPlan: Sendable {
        var tracks: Set<String>
        /// In-place originals to move to the Trash, by asset.
        var trash: [String: URL] = [:]
        /// Sound the app took out of a movie and put beside it.
        var extracted: [URL] = []
        /// Songs whose original cannot be moved: they stay.
        var unreachable = 0
    }

    /// In place, the library's setting decides what happens to the files. A
    /// file holding several tracks is asked about once.
    private func plan(deleting ids: [String], in session: StoreLibrarySession) async throws -> DeletionPlan {
        guard let playback = session.playback else { throw StoreLibrarySessionError.closed }
        let recycles = try await session.deletePolicy() == .recycleSource
        let shared = try await session.read { try $0.tracksSharingMedia(with: ids) }
        let chosen = Dictionary(try await playback.tracks(ids, session: session).map { ($0.id.uuidString, $0) }) { first, _ in first }
        var plan = DeletionPlan(tracks: Set(ids))
        var files: [String: TrackMediaLocator] = [:]
        for (asset, related) in shared.sorted(by: { $0.key < $1.key }) {
            guard let track = related.lazy.compactMap({ chosen[$0] }).first, track.mediaLocator.storageKind == .referenced else { continue }
            var releasesFile = plan.tracks.isSuperset(of: related)
            if recycles, track.mediaSelection != nil {
                switch await askAboutSharedFile(try await playback.tracks(related, session: session)) {
                case nil:
                    plan.tracks.subtract(related)
                    continue
                case true?:
                    plan.tracks.formUnion(related)
                    releasesFile = true
                case false?:
                    releasesFile = false
                }
            }
            // A missing file has nothing to move.
            guard releasesFile, track.availability.isPlayable,
                  recycles || track.mediaLocator.referencedFile?.videoSource != nil else { continue }
            files[asset] = track.mediaLocator
        }
        let resolver = LocalAudioResourceResolver(paths: LibraryPaths(rootURL: session.context.rootURL),
                                                  authorizedSourceRoots: playback.sourceRoots.snapshot())
        for (asset, file) in await Self.resolve(files, with: resolver) {
            switch file {
            case .success(let url?):
                if recycles { plan.trash[asset] = url } else if VideoMusicImporter.isGeneratedAudio(url) { plan.extracted.append(url) }
            case .success(nil):
                break
            case .failure where recycles:
                let kept = plan.tracks.intersection(shared[asset] ?? [])
                plan.tracks.subtract(kept)
                plan.unreachable += kept.count
            case .failure:
                break
            }
        }
        return plan
    }

    /// true: the original goes, with every track in it; false: only the
    /// chosen tracks leave the library; nil: neither.
    private func askAboutSharedFile(_ tracks: [Track]) async -> Bool? {
        guard let uiState, let first = tracks.first else { return nil }
        let tracks = tracks.sorted { ($0.mediaSelection?.trackNumber ?? 0) < ($1.mediaSelection?.trackNumber ?? 0) }
        let path = first.mediaLocator.referencedFile?.lastKnownPath ?? ""
        let choice = await uiState.chooseAudioProgram(
            title: "共享原文件", fileName: (path as NSString).lastPathComponent,
            labels: ["仅移除所选分轨", "删除原文件及全部相关曲目"], selected: 0,
            trackTitles: tracks.map { "\($0.title) — \($0.artist)" }, actionTitle: "继续")
        return choice.map { $0 == 1 }
    }

    /// The files on disk; nil for one that is gone.
    @concurrent
    private nonisolated static func resolve(_ files: [String: TrackMediaLocator],
                                            with resolver: LocalAudioResourceResolver) async -> [String: Result<URL?, LocalAudioResolutionError>] {
        files.mapValues { locator in
            do {
                let resolution = try resolver.resolve(locator)
                resolution.lease.release()
                return .success(resolution.url)
            } catch LocalAudioResolutionError.missing {
                return .success(nil)
            } catch {
                return .failure(error as? LocalAudioResolutionError ?? .permissionDenied)
            }
        }
    }

    // MARK: Drops

    /// A track drop: play now, add to a
    /// playlist, or move to an album or artist.
    public func drop(_ payload: LibraryTrackDragPayload, on target: LibraryTrackDropTarget, sessionID: UUID) async -> Bool {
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
        if noteElsewhere(outcome) { return outcome.changed > 0 }
        if case .playlist = target {
            uiState?.showSidebarNotice(outcome.changed > 0 ? "已添加 \(outcome.changed) 首歌曲" : "歌曲已在播放列表中")
        } else {
            if outcome.changed > 0 { await leavePage(ofEmpty: []) }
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
