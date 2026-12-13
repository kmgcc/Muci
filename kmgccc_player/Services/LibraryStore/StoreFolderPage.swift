//
//  StoreFolderPage.swift
//  kmgccc_player
//
//  The folders page of a v2 library (design §8.1 J): the sources, the
//  chosen source's folder tree and the songs of the chosen folder, each a
//  live query. Rescans, exclusions and playlist bindings are writes and
//  return with the source commands (4c).
//

import Foundation
import MuciLibraryStore
import Observation

@MainActor
@Observable
final class StoreFolderPage {
    enum Selection: Hashable {
        /// Every song of the chosen source.
        case all
        case folder(String)
        /// Songs added one by one.
        case standalone
    }

    let sources = LiveQueryModel<[SourceRow]>()
    let tree = LiveQueryModel<[FolderEntry]>()
    let tracks = LiveQueryModel<[FolderTrackRow]>()
    /// Kept running: the tree shows its row only when it has songs.
    let standalone = LiveQueryModel<[FolderTrackRow]>()

    private(set) var sourceID: String?
    private(set) var selection: Selection = .all

    @ObservationIgnored private weak var session: StoreLibrarySession?
    @ObservationIgnored private weak var browse: LibraryBrowseModel?
    @ObservationIgnored private let playback: StoreTrackListPage.Playback

    init(session: StoreLibrarySession, browse: LibraryBrowseModel, playback: StoreTrackListPage.Playback) {
        self.session = session
        self.browse = browse
        self.playback = playback
    }

    var directorySources: [SourceRow] { (sources.value ?? []).filter { $0.kind == .directory } }
    var selectedSource: SourceRow? { directorySources.first { $0.id == sourceID } }
    var standaloneTracks: [FolderTrackRow] { standalone.value ?? [] }
    var visibleTracks: [FolderTrackRow] {
        (selection == .standalone ? standalone.value : tracks.value) ?? []
    }

    /// Names the queue a row starts (v1's format).
    var queueIdentity: String {
        "folders/\(selection == .standalone ? "standalone" : sourceID ?? "standalone")/\(selection)"
    }

    func start() {
        guard let session else { return }
        let sourcesDependency = ChangeDependency(collections: [.sources, .playlists])
        sources.onValueChanged = { [weak self] in self?.sourcesChanged() }
        sources.start(session: session, dependency: sourcesDependency) { try $0.sources() }
        standalone.start(session: session, classify: Self.classify) { try $0.folderTracks(.standalone) }
    }

    func stop() {
        sources.onValueChanged = nil
        sources.stop()
        tree.stop()
        tracks.stop()
        standalone.stop()
    }

    func select(source id: String) {
        guard let session else { return }
        let changedSource = id != sourceID
        sourceID = id
        selection = .all
        if changedSource {
            tree.start(session: session, classify: Self.classify) { try $0.folderTree(source: id) }
        }
        startTracks()
        if let source = selectedSource { browse?.setFolderSearchScope(sourceID: source.id, title: source.displayName) }
    }

    func select(_ selection: Selection) {
        self.selection = selection
        if selection == .standalone {
            sourceID = nil
            tree.stop()
            tracks.stop()
            browse?.setFolderSearchScope(sourceID: nil, title: "单独添加的歌曲")
        } else {
            startTracks()
        }
    }

    /// Plays the shown songs from `id`, in the listener's play mode.
    func play(from id: String) async throws {
        let ids = visibleTracks.filter(\.available).map(\.id)
        let queue = try await playback.tracks(ids)
        guard let target = UUID(uuidString: id), let index = queue.firstIndex(where: { $0.id == target }) else { return }
        playback.play(queue, .track(index), .librarySelection(queueIdentity))
    }

    /// Queues `id` right after the current song.
    func playNext(_ id: String) async throws {
        let tracks = try await playback.tracks([id])
        _ = playback.playNext(tracks)
    }

    /// v1: keep the chosen source while it exists, else take the first.
    private func sourcesChanged() {
        guard selection != .standalone else { return }
        let directories = directorySources
        if let sourceID, directories.contains(where: { $0.id == sourceID }) { return }
        if let first = directories.first {
            select(source: first.id)
        } else {
            sourceID = nil
            tree.stop()
            tracks.stop()
            browse?.clearFolderSearch()
        }
    }

    private func startTracks() {
        guard let session, let sourceID else { return }
        let folder: String? = if case .folder(let path) = selection { path } else { nil }
        tracks.start(session: session, classify: Self.classify) { try $0.folderTracks(.source(sourceID, folder: folder)) }
    }

    /// Any change to songs, their files or the sources redraws the page;
    /// its lists are values, not row windows.
    private nonisolated static func classify(_ batch: LibraryChangeBatch) -> Invalidation {
        let dependency = ChangeDependency(membership: .all, rows: true, collections: [.sources])
        return dependency.invalidation(by: batch) == .none ? .none : .all
    }
}
