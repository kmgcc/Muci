//
//  LibraryDownloads.swift
//  kmgccc_player
//
//  What menus and pages can do with the files of servers' songs.
//

import MuciFoundation
import MuciLibraryStore
import SwiftUI

@MainActor
public struct LibraryDownloads {
    public enum Subject: Hashable {
        case tracks([String])
        case page(BrowseSelection)
    }

    /// What there is to do with a subject.
    public struct Offer: Equatable {
        /// Songs of servers without a file here.
        public var download: [String] = []
        /// Songs with one, or waiting for it.
        public var remove: [String] = []
        /// Those of `remove` still on their way.
        public var waiting: [String] = []
        /// A playlist whose later songs follow.
        public var isFollowed = false

        public nonisolated init(
            download: [String] = [],
            remove: [String] = [],
            waiting: [String] = [],
            isFollowed: Bool = false
        ) {
            self.download = download
            self.remove = remove
            self.waiting = waiting
            self.isFollowed = isFollowed
        }
    }

    public weak var session: StoreLibrarySession?
    public weak var uiState: UIStateViewModel?

    public init(session: StoreLibrarySession? = nil, uiState: UIStateViewModel? = nil) {
        self.session = session
        self.uiState = uiState
    }

    /// Changes when an offer may.
    public var state: ServerDownloads { session?.downloads?.downloads ?? .init() }

    /// Menus are built synchronously. List rows build theirs before anyone opens
    /// them, so they say what they know; for others these are indexed reads.
    func offer(for subject: Subject, isOnServer: Bool? = nil) -> Offer {
        guard let session, let service = session.downloads, let store = session.store, session.servers?.states.isEmpty == false else { return Offer() }
        if let isOnServer, case .tracks(let ids) = subject {
            return Self.offer(for: subject, onServers: isOnServer ? ids : [], ids: ids, service: service)
        }
        guard let ids = try? Self.songs(of: subject, in: store) else { return Offer() }
        return Self.offer(for: subject, onServers: (try? store.serverSongs(among: ids)) ?? [], ids: ids, service: service)
    }

    private static func offer(for subject: Subject, onServers: [String], ids: [String], service: StoreDownloadService) -> Offer {
        var offer = Offer()
        offer.download = onServers.filter { service.state(of: $0).map { $0.problem != nil } ?? true }
        offer.remove = ids.filter { service.state(of: $0) != nil }
        offer.waiting = offer.remove.filter { service.state(of: $0)?.isWaiting == true }
        if case .page(.playlist(let id)) = subject { offer.isFollowed = service.downloads.playlists.contains(id) }
        return offer
    }

    /// The same for a page, read off the main thread.
    public func pageOffer(_ selection: BrowseSelection) async -> Offer {
        guard let session, session.servers?.states.isEmpty == false else { return Offer() }
        guard let found = try? await session.read({ store in
            let ids = try Self.songs(of: .page(selection), in: store)
            return (ids: ids, onServers: try store.serverSongs(among: ids))
        }), let service = session.downloads else { return Offer() }
        return Self.offer(for: .page(selection), onServers: found.onServers, ids: found.ids, service: service)
    }

    private nonisolated static func songs(of subject: Subject, in store: LibraryStore) throws -> [String] {
        switch subject {
        case .tracks(let ids): ids
        case .page(let selection):
            if let scope = selection.trackScope { try store.trackIDs(scope: scope, sort: .title).value } else { [] }
        }
    }

    /// False: it could not be asked for.
    @discardableResult
    public func download(_ subject: Subject, _ offer: Offer) -> Task<Bool, Never> {
        attempt("未能开始下载") { service in
            if case .page(.playlist(let id)) = subject { return try await service.follow(playlist: id, true, songs: offer.download) }
            try await service.request(offer.download)
        }
    }

    @discardableResult
    func remove(_ subject: Subject, _ offer: Offer) -> Task<Bool, Never> {
        attempt("未能移除下载") { service in
            if case .page(.playlist(let id)) = subject, offer.isFollowed { return try await service.follow(playlist: id, false) }
            try await service.remove(offer.remove)
        }
    }

    private func attempt(_ notice: String, _ body: @escaping @MainActor (StoreDownloadService) async throws -> Void) -> Task<Bool, Never> {
        let service = session?.downloads
        return Task {
            guard let service else { return false }
            do { try await body(service) } catch {
                Log.error("[Downloads] \(notice): \(error)", category: .library)
                uiState?.showSidebarNotice(notice, style: .warning)
                return false
            }
            return true
        }
    }
}

/// Nothing for songs no server has.
public struct DownloadMenuItems: View {
    public let downloads: LibraryDownloads?
    public let subject: LibraryDownloads.Subject
    /// Of every song in `subject`; `nil` looks it up.
    public var isOnServer: Bool?

    public init(downloads: LibraryDownloads?, subject: LibraryDownloads.Subject, isOnServer: Bool? = nil) {
        self.downloads = downloads
        self.subject = subject
        self.isOnServer = isOnServer
    }

    public var body: some View {
        if let downloads {
            let offer = downloads.offer(for: subject, isOnServer: isOnServer)
            let downloadsMore = !offer.download.isEmpty && !offer.isFollowed
            if downloadsMore || removes(offer) {
                if downloadsMore {
                    Button { downloads.download(subject, offer) } label: { Label("下载", systemImage: "arrow.down.circle") }
                }
                if removes(offer) {
                    Button { downloads.remove(subject, offer) } label: { Label("移除下载", systemImage: "minus.circle") }
                }
                Divider()
            }
        }
    }

    /// The files of a whole page are let go of by selecting its songs; only a
    /// playlist that keeps downloading can be told to stop.
    private func removes(_ offer: LibraryDownloads.Offer) -> Bool {
        if case .page = subject { offer.isFollowed } else { !offer.remove.isEmpty }
    }
}
