//
//  LibraryDownloads.swift
//  kmgccc_player
//
//  What menus and pages can do with the files of servers' songs.
//

import MuciLibraryStore
import SwiftUI

@MainActor
struct LibraryDownloads {
    enum Subject: Hashable {
        case tracks([String])
        case page(BrowseSelection)
    }

    /// What there is to do with a subject.
    struct Offer: Equatable {
        /// Songs of servers without a file here.
        var download: [String] = []
        /// Songs with one, or waiting for it.
        var remove: [String] = []
        /// A playlist whose later songs follow.
        var isFollowed = false

        var isEmpty: Bool { download.isEmpty && remove.isEmpty && !isFollowed }
        var isDone: Bool { isFollowed || (download.isEmpty && !remove.isEmpty) }
    }

    weak var session: StoreLibrarySession?
    weak var uiState: UIStateViewModel?

    /// Changes when an offer may.
    var state: ServerDownloads { session?.downloads?.downloads ?? .init() }

    /// Menus are built synchronously, and these are indexed reads.
    func offer(for subject: Subject) -> Offer {
        guard let session, let service = session.downloads, let store = session.store, session.servers?.states.isEmpty == false else { return Offer() }
        guard let ids = try? Self.songs(of: subject, in: store) else { return Offer() }
        return Self.offer(for: subject, onServers: (try? store.serverSongs(among: ids)) ?? [], ids: ids, service: service)
    }

    private static func offer(for subject: Subject, onServers: [String], ids: [String], service: StoreDownloadService) -> Offer {
        var offer = Offer()
        offer.download = onServers.filter { service.state(of: $0).map { $0.problem != nil } ?? true }
        offer.remove = ids.filter { service.state(of: $0) != nil }
        if case .page(.playlist(let id)) = subject { offer.isFollowed = service.downloads.playlists.contains(id) }
        return offer
    }

    /// The same for a page, read off the main thread.
    func pageOffer(_ selection: BrowseSelection) async -> Offer {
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

    func download(_ subject: Subject, _ offer: Offer) {
        attempt("未能开始下载") { service in
            if case .page(.playlist(let id)) = subject { return try await service.follow(playlist: id, true) }
            try await service.request(offer.download)
        }
    }

    func remove(_ subject: Subject, _ offer: Offer) {
        attempt("未能移除下载") { service in
            if case .page(.playlist(let id)) = subject, offer.isFollowed { return try await service.follow(playlist: id, false) }
            try await service.remove(offer.remove)
        }
    }

    private func attempt(_ notice: String, _ body: @escaping @MainActor (StoreDownloadService) async throws -> Void) {
        guard let service = session?.downloads else { return }
        Task {
            do { try await body(service) } catch {
                Log.error("[Downloads] \(notice): \(error)", category: .library)
                uiState?.showSidebarNotice(notice, style: .warning)
            }
        }
    }
}

/// Nothing for songs no server has.
struct DownloadMenuItems: View {
    let downloads: LibraryDownloads?
    let subject: LibraryDownloads.Subject

    var body: some View {
        if let downloads {
            let offer = downloads.offer(for: subject)
            if !offer.isEmpty {
                if !offer.download.isEmpty, !offer.isFollowed {
                    Button { downloads.download(subject, offer) } label: { Label("下载", systemImage: "arrow.down.circle") }
                }
                if !offer.remove.isEmpty || offer.isFollowed {
                    Button { downloads.remove(subject, offer) } label: { Label("移除下载", systemImage: "minus.circle") }
                }
                Divider()
            }
        }
    }
}
