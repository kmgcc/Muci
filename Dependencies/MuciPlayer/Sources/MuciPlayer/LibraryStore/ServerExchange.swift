//
//  ServerExchange.swift
//  kmgccc_player
//
//  One round between the library and a server: plays, likes and playlists.
//  What changed here goes first, so that the server's answer is current.
//

import Foundation
import MuciFoundation
import MuciLibraryStore
import PluginKit

@MainActor
struct ServerExchange {
    struct Scope {
        /// Also reads what changed on the server.
        var readsServer = false
        /// The list of songs was just read: what is gone from the server's
        /// likes and playlists was taken out by someone.
        var listIsFresh = false

        mutating func formUnion(_ other: Scope) {
            readsServer = readsServer || other.readsServer
            listIsFresh = listIsFresh || other.listIsFresh
        }
    }

    let server: String
    let plugin: PluginInstance
    let session: StoreLibrarySession

    /// Returns whether something is gone from the server that calls for its
    /// list of songs before it goes here.
    func run(_ scope: Scope) async throws -> Bool {
        var needsList = false
        try await step("plays") { try await sendPlays() }
        try await step("likes") {
            try await sendLikes()
            if scope.readsServer, try await readLikes(listIsFresh: scope.listIsFresh) { needsList = true }
        }
        try await step("playlists") {
            try await deletePlaylists()
            if scope.readsServer {
                if try await readPlaylists(listIsFresh: scope.listIsFresh) { needsList = true }
            } else {
                try await sendPlaylists(listed: nil)
            }
        }
        return needsList
    }

    /// Trouble with one thing leaves the others to go on, unless the server
    /// itself is out of reach.
    private func step(_ name: String, _ body: () async throws -> Void) async throws {
        do { try await body() } catch {
            guard Self.isAboutOneThing(error) else { throw error }
            Log.warning("[Servers] \(name) not exchanged: \(error)", category: .library)
        }
    }

    private static func isAboutOneThing(_ error: any Error) -> Bool {
        switch error as? SourceError {
        case .notSupported, .notOffered, .notPermitted, .notFound, .failed: true
        default: false
        }
    }

    /// The server turned down this song or playlist; it may take the next.
    private static func isAboutOneItem(_ error: any Error) -> Bool {
        switch error as? SourceError {
        case .notPermitted, .notFound, .failed: true
        default: false
        }
    }

    // MARK: Plays

    private func sendPlays() async throws {
        while let plays = try? await session.read({ [server] in try $0.pendingPlays(server) }), !plays.isEmpty {
            for play in plays {
                try Task.checkCancellation()
                try await send(play)
                try await session.write { try await $0.removePendingPlay(play.id) }
            }
        }
    }

    private func send(_ play: PendingPlay) async throws {
        let item = play.itemID, time = Date(timeIntervalSince1970: Double(play.playedAt) / 1000)
        do {
            if play.wasSent {
                // Without a clear no, it is not counted a second time.
                let has = try await plugin.run(.reportPlay, on: .track(item), with: \.plays) { try await $0.hasPlay(of: item, at: time) }
                guard has == false else { return }
            } else {
                try await session.write { try await $0.markPlaySent(play.id, true) }
            }
            try await plugin.run(.reportPlay, on: .track(item), with: \.plays) { try await $0.reportPlay(of: item, at: time) }
        } catch {
            guard Self.isAboutOneThing(error) else { throw error }
            Log.debug("[Servers] play not taken: \(error)", category: .library)
        }
    }

    // MARK: Likes

    private func sendLikes() async throws {
        for like in try await session.read({ [server] in try $0.pendingLikes(server) }) {
            try Task.checkCancellation()
            let item = like.itemID, liked = like.liked, server = server
            do {
                try await plugin.run(.setFavorite, on: .track(item), with: \.favorites) { try await $0.setFavorite(item, liked) }
                try await session.write { try await $0.likeSent(like, server: server) }
            } catch SourceError.notFound {
                try await session.write { try await $0.likeSent(like, server: server, isKnown: false) }
            } catch {
                // It waits for the next round; the others go on.
                guard Self.isAboutOneItem(error) else { throw error }
                Log.warning("[Servers] like not sent: \(error)", category: .library)
            }
        }
    }

    private func readLikes(listIsFresh: Bool) async throws -> Bool {
        var liked: Set<String> = [], times: [String: Int64] = [:], next: Int? = 0
        while let offset = next {
            let page = try await plugin.run(.readFavorites, with: \.favorites, timeout: .seconds(60)) { try await $0.favorites(from: offset) }
            let known = liked.count
            liked.formUnion(page.items.map(\.id))
            for song in page.items { times[song.id] = song.favoriteSince.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) } }
            next = liked.count > known ? page.next : nil
        }
        let all = liked, since = times, server = server
        return try await session.write { try await $0.putServerLikes(all, at: since, server: server, listIsFresh: listIsFresh) }
    }

    // MARK: Playlists

    private func deletePlaylists() async throws {
        let server = server
        for id in try await session.read({ try $0.deletedServerPlaylists(server) }) {
            do { try await delete(id) } catch {
                // Where it may not be deleted it comes back with the next reading.
                guard Self.isAboutOneThing(error) else { throw error }
            }
            try await session.write { try await $0.serverPlaylistDeleted(id, server: server) }
        }
    }

    private func delete(_ id: String) async throws {
        try await plugin.run(.editPlaylist, on: .playlist(id), with: \.playlistEditing) { try await $0.deletePlaylist(id) }
    }

    private func songs(_ id: String) async throws -> [String] {
        try await plugin.run(.readPlaylists, on: .playlist(id), with: \.playlists, timeout: .seconds(60)) { try await $0.tracks(inPlaylist: id) }.map(\.id)
    }

    private func readPlaylists(listIsFresh: Bool) async throws -> Bool {
        let server = server
        let listed = try await plugin.run(.readPlaylists, with: \.playlists) { try await $0.playlists() }
        var there = Set(listed.map(\.id))
        // One of ours that got there without us hearing of it must not come
        // back as another.
        there.formUnion(try await createPlaylists(listed: listed))
        let links = try await session.read { try $0.linkedPlaylists(server) }
        for list in listed {
            try Task.checkCancellation()
            let link = links.first { $0.remoteID == list.id }
            var known = ServerPlaylist(id: list.id, name: list.title, comment: list.comment ?? "", isEditable: list.isEditable ?? true, revision: list.revision)
            // Lists a server fills by rules change without a new revision.
            if link == nil || !known.isEditable || list.revision == nil || list.revision != link?.revision {
                do { known.items = try await songs(list.id) } catch {
                    // The library keeps it as it was.
                    guard Self.isAboutOneItem(error) else { throw error }
                    Log.warning("[Servers] playlist not read: \(error)", category: .library)
                    continue
                }
            }
            let list = known
            try await session.write { try await $0.putServerPlaylist(list, server: server) }
        }
        try await sendPlaylists(listed: listed)
        let ids = there
        guard listIsFresh else { return links.contains { link in link.remoteID.map { !ids.contains($0) } ?? false } }
        try await session.write { try await $0.finishServerPlaylists(server, listed: ids) }
        return false
    }

    private func sendPlaylists(listed: [SourcePlaylist]?) async throws {
        if listed == nil { _ = try await createPlaylists(listed: nil) }
        let server = server
        for list in try await session.read({ try $0.linkedPlaylists(server) }) where list.isEditable && (list.edits > 0 || list.hasNewName) {
            try Task.checkCancellation()
            guard let id = list.remoteID else { continue }
            do { try await send(list, to: id) } catch {
                guard Self.isAboutOneThing(error) else { throw error }
                Log.warning("[Servers] playlist not sent: \(error)", category: .library)
            }
        }
    }

    private func send(_ list: LinkedPlaylist, to id: String) async throws {
        if list.hasNewName { try await describe(list, as: id) }
        guard list.edits > 0 else { return }
        let there = try await songs(id), server = server
        let wanted = list.merged(with: there)
        if wanted != there {
            // Adding alone cannot lose what someone else changes right now.
            let new = wanted.starts(with: there) ? Array(wanted.dropFirst(there.count)) : nil
            try await plugin.run(.editPlaylist, on: .playlist(id), with: \.playlistEditing, timeout: .seconds(60)) {
                if let new { try await $0.addTracks(new, toPlaylist: id) } else { try await $0.replaceTracks(wanted, inPlaylist: id) }
            }
        }
        try await session.write { try await $0.serverPlaylistSent(list, items: wanted, server: server) }
    }

    private func describe(_ list: LinkedPlaylist, as id: String) async throws {
        let name = list.name, comment = list.comment
        try await plugin.run(.editPlaylist, on: .playlist(id), with: \.playlistEditing) { try await $0.describePlaylist(id, title: name, comment: comment) }
        try await session.write { try await $0.serverPlaylistRenamed(list.id, name: name, comment: comment) }
    }

    /// Playlists made here for the server. Returns their IDs there.
    private func createPlaylists(listed: [SourcePlaylist]?) async throws -> [String] {
        let server = server
        let links = try await session.read { try $0.linkedPlaylists(server) }
        guard links.contains(where: { $0.remoteID == nil }) else { return [] }
        let there: [SourcePlaylist]
        if let listed { there = listed } else {
            there = try await plugin.run(.readPlaylists, with: \.playlists) { try await $0.playlists() }
        }
        var taken = Set(links.compactMap(\.remoteID)), created: [String] = []
        for list in links where list.remoteID == nil {
            let name = list.name, items = list.items
            // The same one, made when the answer got lost.
            let made: SourcePlaylist
            if let same = there.first(where: { !taken.contains($0.id) && $0.title == name && $0.trackCount == items.count && $0.isEditable != false }) {
                made = same
            } else {
                do {
                    made = try await plugin.run(.editPlaylist, with: \.playlistEditing, timeout: .seconds(60)) { try await $0.createPlaylist(name, tracks: items) }
                } catch {
                    guard Self.isAboutOneItem(error) else { throw error }
                    Log.warning("[Servers] playlist not made: \(error)", category: .library)
                    continue
                }
            }
            taken.insert(made.id)
            do { try await session.write { try await $0.serverPlaylistCreated(list.id, remoteID: made.id, name: name, comment: "") } } catch CommandError.notFound {
                // Deleted here in the meantime.
                try await delete(made.id)
                continue
            }
            created.append(made.id)
            try await session.write { try await $0.serverPlaylistSent(list, items: items, server: server) }
        }
        return created
    }
}
