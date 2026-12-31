//
//  StoreFolderPage.swift
//  kmgccc_player
//
//  The music sources page of a library (design §8.1 J): the folders and
//  servers, what the chosen one is divided into and the songs of the chosen
//  part, each a live query.
//

import Foundation
import MuciLibraryStore
import MuciModels
import Observation

@MainActor
@Observable
public final class StoreFolderPage {
    public enum Selection: Hashable {
        /// Every song of the chosen source.
        case all
        case folder(String)
        /// Songs added one by one.
        case standalone
        /// A server's songs, or those of one album or artist.
        case server(String, ServerPart?)
    }

    /// What was open when the page was left.
    public struct Place {
        public var sourceID: String?
        public var selection: Selection
        public var openFolders: [String: Set<String>]
        public var openServerLists: Set<ServerList>

        public nonisolated init(
            sourceID: String? = nil,
            selection: Selection,
            openFolders: [String: Set<String>],
            openServerLists: Set<ServerList>
        ) {
            self.sourceID = sourceID
            self.selection = selection
            self.openFolders = openFolders
            self.openServerLists = openServerLists
        }
    }

    /// The two lists a server opens into.
    public nonisolated enum ServerList: Hashable, CaseIterable, Sendable { case albums, artists }

    /// A folder as the tree shows it.
    public struct FolderNode: Identifiable, Equatable {
        public var entry: FolderEntry
        /// Nil: nothing to fold, or a search shows all it found.
        public var isOpen: Bool?

        public var id: String { entry.path }
    }

    let sources = LiveQueryModel<[SourceRow]>()
    let tree = LiveQueryModel<[FolderEntry]>()
    let tracks = LiveQueryModel<[FolderTrackRow]>()
    /// Kept running: the tree shows its row only when it has songs.
    public let standalone = LiveQueryModel<[FolderTrackRow]>()
    public let servers = LiveQueryModel<[ServerOverview]>()
    /// Albums and artists of the chosen server.
    public let serverGroups = LiveQueryModel<ServerGroups>()
    private var openServerLists: Set<ServerList> = []
    /// Asking the server for songs the library has not read yet.
    public private(set) var isAskingServer = false
    @ObservationIgnored private var serverSearch: Task<Void, Never>?

    /// Every song of the source, read while the page is searched: the tree
    /// then shows the folders that hold a match.
    private let searched = LiveQueryModel<[FolderTrackRow]>()
    private(set) var searchText = ""

    public private(set) var sourceID: String?
    public private(set) var selection: Selection = .all
    /// Folders start closed, by source.
    private var openFolders: [String: Set<String>] = [:]
    private var isSourceFolded = false

    @ObservationIgnored private weak var session: StoreLibrarySession?
    @ObservationIgnored private weak var browse: LibraryBrowseModel?
    @ObservationIgnored private let playback: StoreTrackListPage.Playback

    public init(session: StoreLibrarySession, browse: LibraryBrowseModel, playback: StoreTrackListPage.Playback) {
        self.session = session
        self.browse = browse
        self.playback = playback
    }

    public var directorySources: [SourceRow] { (sources.value ?? []).filter { $0.kind == .directory } }
    public var selectedSource: SourceRow? { directorySources.first { $0.id == sourceID } }
    public var isSearching: Bool { !searchText.isEmpty }
    public var serverID: String? { if case .server(let id, _) = selection { id } else { nil } }
    public var selectedServer: ServerOverview? { serverID.flatMap { id in servers.value?.first { $0.id == id } } }
    public var isEmpty: Bool { directorySources.isEmpty && servers.value?.isEmpty != false && standalone.value?.isEmpty != false }
    public var isLoaded: Bool { sources.value != nil && servers.value != nil }
    public var standaloneTracks: [FolderTrackRow] { matching(standalone.value ?? []) { [$0.title, $0.artist, $0.path].joined(separator: " ") } }
    public var visibleTracks: [FolderTrackRow] {
        guard selection != .standalone else { return standaloneTracks }
        let shown = tracks.value ?? []
        if serverID != nil { return matching(shown) { "\($0.title) \($0.artist) \($0.album)" } }
        return sourceMatches ? shown : matching(shown, by: \.path)
    }

    // MARK: Tree

    /// The chosen source's folders in open ones, each right above its own.
    public var folderNodes: [FolderNode] {
        guard !isSearching else { return foundFolders.map { FolderNode(entry: $0) } }
        guard let sourceID, !isSourceFolded else { return [] }
        let entries = tree.value ?? []
        let parents = Set(entries.map(\.parent))
        let open = openFolders[sourceID] ?? []
        // The top folders' parent is "".
        var shown: Set<String> = [""]
        var nodes: [FolderNode] = []
        for entry in entries where shown.contains(entry.parent) {
            let isOpen = open.contains(entry.path)
            nodes.append(FolderNode(entry: entry, isOpen: parents.contains(entry.path) ? isOpen : nil))
            if isOpen { shown.insert(entry.path) }
        }
        return nodes
    }

    /// Nil: the source has no folders to fold, or a search shows them.
    public func isOpen(source id: String) -> Bool? {
        guard id == sourceID, !isSearching, tree.value?.isEmpty == false else { return nil }
        return !isSourceFolded
    }

    /// Folds the chosen source; choosing another one unfolds. As in Finder,
    /// folding takes over a selection it would hide.
    public func setSourceOpen(_ isOpen: Bool) {
        isSourceFolded = !isOpen
        if !isOpen, case .folder = selection { select(.all) }
    }

    public func setOpen(_ isOpen: Bool, folder path: String) {
        guard let sourceID else { return }
        if isOpen {
            openFolders[sourceID, default: []].insert(path)
        } else {
            openFolders[sourceID]?.remove(path)
            if case .folder(let chosen) = selection, chosen.hasPrefix(path + "/") { select(.folder(path)) }
        }
    }

    /// A song's path below the folder whose songs the page lists.
    public func shownPath(of track: FolderTrackRow) -> String {
        guard case .folder(let folder) = selection, !folder.isEmpty, track.path.hasPrefix(folder + "/") else { return track.path }
        return String(track.path.dropFirst(folder.count + 1))
    }

    // MARK: Servers

    public func isOpen(_ list: ServerList) -> Bool { isSearching || openServerLists.contains(list) }

    public func setOpen(_ isOpen: Bool, _ list: ServerList) {
        if isOpen { openServerLists.insert(list) } else { openServerLists.remove(list) }
    }

    /// Its albums or artists; while searching, those whose name has the text.
    public func groups(_ list: ServerList) -> [ServerGroup] {
        guard let all = serverGroups.value else { return [] }
        let groups = list == .albums ? all.albums : all.artists
        return isSearching ? groups.filter { "\($0.name) \($0.detail)".localizedCaseInsensitiveContains(searchText) } : groups
    }

    public func select(server id: String, part: ServerPart? = nil) {
        guard let session else { return }
        let isNew = id != serverID
        selection = .server(id, part)
        if isNew {
            sourceID = nil
            openServerLists = []
            tree.stop()
            searched.stop()
            serverSearch?.cancel()
            isAskingServer = false
            serverGroups.stop()
            serverGroups.start(session: session, classify: Self.classify) { try $0.serverGroups(id) }
            browse?.setFolderSearchScope(sourceID: id, title: selectedServer?.server.displayName ?? "")
        }
        tracks.stop()
        tracks.start(session: session, classify: Self.classify) { try $0.folderTracks(.server(id, part: part)) }
    }

    /// Songs added to the server since its list was read join the library
    /// and appear among the matches.
    private func askServer() {
        serverSearch?.cancel()
        isAskingServer = false
        guard isSearching, let id = serverID, let service = session?.servers, service.states[id]?.problem == nil else { return }
        let text = searchText
        serverSearch = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            self?.isAskingServer = true
            await service.findSongs(matching: text, on: id)
            guard !Task.isCancelled else { return }
            self?.isAskingServer = false
        }
    }

    private func leaveServer() {
        serverSearch?.cancel()
        isAskingServer = false
        serverGroups.stop()
    }

    /// The folders the tree shows while searching: those named by the text
    /// or holding a song whose path has it, with the folders above them.
    var foundFolders: [FolderEntry] {
        let entries = tree.value ?? []
        guard !sourceMatches else { return entries }
        var found = Set(entries.map(\.path).filter { $0.localizedCaseInsensitiveContains(searchText) })
        var inRoot = 0
        for track in matching(searched.value ?? [], by: \.path) {
            var folders = track.path.split(separator: "/").dropLast()
            if folders.isEmpty { inRoot += 1 }
            while !folders.isEmpty {
                found.insert(folders.joined(separator: "/"))
                folders.removeLast()
            }
        }
        var result = entries.filter { found.contains($0.path) }
        if inRoot > 0, !result.contains(where: \.path.isEmpty) {
            result.insert(FolderEntry(path: "", trackCount: inRoot, isExcluded: false), at: 0)
        }
        return result
    }

    /// A pasted source path: all of its songs stay.
    private var sourceMatches: Bool {
        isSearching && selectedSource?.lastKnownPath.localizedCaseInsensitiveContains(searchText) == true
    }

    private func matching(_ rows: [FolderTrackRow], by text: (FolderTrackRow) -> String) -> [FolderTrackRow] {
        isSearching ? rows.filter { text($0).localizedCaseInsensitiveContains(searchText) } : rows
    }

    public func search(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text != searchText else { return }
        let wasSearching = isSearching
        searchText = text
        if isSearching != wasSearching { followSearched() }
        askServer()
    }

    private func followSearched() {
        guard isSearching, let session, let sourceID else { return searched.stop() }
        searched.start(session: session, classify: Self.classify) { try $0.folderTracks(.source(sourceID, folder: nil)) }
    }

    /// Names the queue a row starts (v1's format).
    public var queueIdentity: String {
        switch selection {
        case .server(let id, nil): "servers/\(id)"
        case .server(let id, .album(let album)): "servers/\(id)/album/\(album)"
        case .server(let id, .artist(let artist)): "servers/\(id)/artist/\(artist)"
        case .server(let id, .downloaded): "servers/\(id)/downloaded"
        case .server(let id, .gone): "servers/\(id)/gone"
        default: "folders/\(selection == .standalone ? "standalone" : sourceID ?? "standalone")/\(selection)"
        }
    }

    public func start() {
        guard let session else { return }
        let sourcesDependency = ChangeDependency(collections: [.sources, .playlists])
        sources.onValueChanged = { [weak self] in self?.sourcesChanged() }
        sources.start(session: session, dependency: sourcesDependency) { try $0.sources() }
        standalone.start(session: session, classify: Self.classify) { try $0.folderTracks(.standalone) }
        servers.onValueChanged = { [weak self] in self?.sourcesChanged() }
        servers.startServers(in: session)
    }

    public func stop() {
        if isLoaded, !isEmpty {
            browse?.folderPlace = Place(sourceID: sourceID, selection: selection, openFolders: openFolders, openServerLists: openServerLists)
        }
        sources.onValueChanged = nil
        sources.stop()
        tree.stop()
        tracks.stop()
        standalone.stop()
        searched.stop()
        servers.onValueChanged = nil
        servers.stop()
        leaveServer()
    }

    public func select(source id: String) {
        guard let session else { return }
        let changedSource = id != sourceID
        leaveServer()
        sourceID = id
        selection = .all
        if changedSource {
            isSourceFolded = false
            tree.stop()
            tracks.stop()
            searched.stop()
            tree.start(session: session, classify: Self.classify) { try $0.folderTree(source: id) }
            followSearched()
        }
        startTracks()
        if let source = selectedSource { browse?.setFolderSearchScope(sourceID: source.id, title: source.displayName) }
    }

    public func select(_ selection: Selection) {
        if case .server(let id, let part) = selection { return select(server: id, part: part) }
        self.selection = selection
        if selection == .standalone {
            leaveServer()
            sourceID = nil
            tree.stop()
            tracks.stop()
            searched.stop()
            browse?.setFolderSearchScope(sourceID: nil, title: "单独添加的歌曲")
        } else {
            startTracks()
        }
    }

    /// Plays the shown songs from `id`, in the listener's play mode.
    public func play(from id: String) async throws {
        let ids = visibleTracks.filter(\.available).map(\.id)
        let queue = try await playback.tracks(ids)
        guard let target = UUID(uuidString: id), let index = queue.firstIndex(where: { $0.id == target }) else { return }
        playback.play(queue, .track(index), .librarySelection(queueIdentity))
    }

    /// Queues `id` right after the current song.
    public func playNext(_ id: String) async throws {
        let tracks = try await playback.tracks([id])
        _ = playback.playNext(tracks)
    }

    /// `false`: what was open is no longer there.
    private func go(to place: Place) -> Bool {
        openFolders = place.openFolders
        switch place.selection {
        case .server(let id, let part):
            guard servers.value?.contains(where: { $0.id == id }) == true else { return false }
            select(server: id, part: part)
            openServerLists = place.openServerLists
        case .standalone:
            select(.standalone)
        case .all, .folder:
            guard let id = place.sourceID, directorySources.contains(where: { $0.id == id }) else { return false }
            select(source: id)
            if case .folder = place.selection { select(place.selection) }
        }
        return true
    }

    /// Keep the chosen source while it exists, else take the first: a
    /// folder, or a server in a library without folders.
    private func sourcesChanged() {
        guard selection != .standalone, isLoaded else { return }
        if serverID != nil {
            if selectedServer != nil { return }
            leaveServer()
            tracks.stop()
            selection = .all
        }
        let directories = directorySources
        if let sourceID, directories.contains(where: { $0.id == sourceID }) { return }
        if let place = browse?.folderPlace {
            browse?.folderPlace = nil
            if go(to: place) { return }
        }
        if let first = directories.first {
            select(source: first.id)
        } else if let server = servers.value?.first {
            select(server: server.id)
        } else {
            sourceID = nil
            tree.stop()
            tracks.stop()
            searched.stop()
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
