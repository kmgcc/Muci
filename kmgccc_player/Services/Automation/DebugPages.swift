//
//  DebugPages.swift
//  kmgccc_player
//
//  Opens the pages where libraries and sources are set up, in Debug builds
//  only, so they can be looked at without taking the pointer. A server's
//  password comes from the login keychain and is never part of a request, an
//  answer or the log.
//
//  page.settings    category, anchor
//  page.setup       step: library, music, server, added, close
//  page.sheet       name: picker, playlist, source, server, sync, plugin, track and sources (trackID);
//                   closes with name: close
//  page.source      a server on the sources page, the first or by name; album, artist: one of its lists
//                   part: downloaded, gone
//  page.playlist    list: opens a playlist's page
//  page.search      text; searches the source shown
//  page.scroll      points per second, seconds, list: 0 is the longest on the page; from: 0...1;
//                   answers with the time between frames
//  page.onboarding  step: open, next, back, local, server, close
//  page.snapshot    folder; the App draws its own windows into PNG files
//  server.verify    server, account, service    into the new library's sources
//  server.create    name, folder                the new library, as collected
//  server.add       server, account, service    into the open library
//  server.remove    name
//  server.state                                 the open library and its servers
//  server.lyrics                                asks the servers for every song's lyrics
//  server.remote                                what the first server itself says of likes, plays and playlists;
//                                               op: like, unlike (item), set, make, delete (list, items: a,b)
//                                               change it as another player would
//  server.edit                                  op: liked, disliked, none (trackID), make (name), delete (list), read: as the window does
//  server.downloads     op: get, drop (trackID), follow, unfollow (list), clear (gone songs), cache (limit in MB), empty,
//                       reasons, read (every list of songs), sync (on: removes what is gone); answers with the files and the cache
//  recording.sources    trackID                 its versions and what may be the same
//  recording.merge      trackID, otherID
//  recording.separate   trackID
//  recording.play       trackID, versionID: goes on from that version
//

import MuciBackgroundWork
import MuciInterface
import MuciLibraryPages
import MuciModels
import MuciPlayer
import MuciTheme

#if DEBUG

import AppKit
import MuciLibraryStore
import PlayerAutomationProtocol
import PluginKit
import SwiftUI

@MainActor
enum DebugPages {
    private static var window: NSWindow?

    static func perform(_ action: String, params: [String: AutomationJSONValue],
                        appSession: AppSessionHost) async throws -> AutomationJSONValue {
        let flow = appSession.librarySetupFlow
        switch action {
        case "page.settings":
            guard let category = params["category"]?.stringValue.flatMap(SettingsCategory.init(rawValue:)) else {
                throw DebugActionError("page.settings needs a category.")
            }
            appSession.uiState.requestSettingsNavigation(category: category, anchor: params["anchor"]?.stringValue)

        case "page.setup":
            if flow.presentation == .none {
                flow.present(.setup(.referenced))
                LibrarySetupPanelPresenter.present(appSession: appSession)
            }
            switch params["step"]?.stringValue {
            case "library": flow.step = .library
            case "music": flow.choose(.localFiles)
            case "server":
                guard let type = serverType else { throw DebugActionError("No server plugin.") }
                flow.choose(type)
            case "added": flow.acceptLocalFiles()
            case "close": flow.dismiss()
            default: throw DebugActionError("Unknown step.")
            }

        case "page.sheet":
            window?.close()
            window = nil
            guard let name = params["name"]?.stringValue, name != "close" else { break }
            guard let session = appSession.storeSession, let service = session.servers,
                  let plugin = MusicPlugins.shared.installed.first?.descriptor else { throw DebugActionError("No library is open.") }
            let view: AnyView = switch name {
            case "picker": AnyView(MusicSourcePicker { _ in })
            case "playlist": AnyView(PlaylistEditSheet(writes: StoreLibraryWrites(session: session, uiState: appSession.uiState), servers: service.playlistServers))
            case "source": AnyView(MusicSourceSheet(service: service, libraryName: session.info?.displayName ?? "", asksForMode: session.mode == .undecided))
            case "server":
                AnyView(MusicSourceSheet(service: service, draft: try await session.read { try $0.servers() }.first.map { ServerDraft($0) }
                    ?? ServerDraft(pluginID: plugin.id)))
            case "sync":
                if let sync = session.deviceSync, let server = try await session.read({ try $0.servers() }).first {
                    AnyView(MuciSyncSheet(server: server, service: sync))
                } else {
                    throw DebugActionError("No server.")
                }
            case "plugin":
                AnyView(PluginDetailSettingsView(pluginID: plugin.id).groupBoxStyle(SettingsWindowGroupBoxStyle()).frame(width: 760, height: 520))
            case "track": AnyView(TrackEditSheet(editor: StoreTrackEditor(session: session), trackID: try trackID(params)))
            case "status": AnyView(TrackStatusSection(trackID: try trackID(params)).padding(20).frame(width: 550))
            case "sources":
                AnyView(TrackSourcesSection(editor: StoreTrackEditor(session: session), trackID: try trackID(params)).padding(20).frame(width: 550))
            default: throw DebugActionError("Unknown sheet.")
            }
            guard let environment = WindowLibraryEnvironment(appSession) else { throw DebugActionError("The library is not ready.") }
            let shown = NSWindow(contentViewController: NSHostingController(rootView: view
                .windowLibraryEnvironment(environment)
                .environment(AppSettings.shared)
                .appPopupAppearance()
                .environmentObject(appSession)
                .environmentObject(ThemeStore.shared)))
            shown.title = "Debug \(name)"
            shown.isReleasedWhenClosed = false
            shown.orderFront(nil)
            window = shown

        case "page.onboarding":
            let step = params["step"]?.stringValue
            if step == "open" {
                appSession.onboarding.requestRevisit()
                break
            }
            guard let model = appSession.onboarding.debugModel else { throw DebugActionError("The onboarding is not open.") }
            switch step {
            case "next": model.performPrimaryAction()
            case "back": model.goBack()
            case "close": model.finish(entersFullscreen: false)
            case "local": model.choose(.localFiles)
            case "server": if let serverType { model.choose(serverType) }
            default: throw DebugActionError("Unknown step.")
            }

        case "page.snapshot":
            guard let folder = params["folder"]?.stringValue else { throw DebugActionError("page.snapshot needs a folder.") }
            return .object(["files": .array(try snapshot(into: URL(fileURLWithPath: folder, isDirectory: true)).map { .string($0) })])

        case "page.source":
            guard let session = appSession.storeSession, let browse = session.browse,
                  let server = try await session.read({ try $0.servers() }).first(where: { server in
                      params["name"]?.stringValue.map { server.displayName == $0 } ?? true
                  }) else { throw DebugActionError("No server.") }
            let part = params["album"]?.stringValue.map(ServerPart.album) ?? params["artist"]?.stringValue.map(ServerPart.artist)
                ?? ["downloaded": .downloaded, "gone": .gone][params["part"]?.stringValue ?? ""]
            browse.select(.home)
            appSession.uiState.showLibrary()
            // The page goes when its view does.
            try await Task.sleep(for: .milliseconds(600))
            browse.folderPlace = .init(sourceID: nil, selection: .server(server.id, part), openFolders: [:],
                                       openServerLists: Set(StoreFolderPage.ServerList.allCases))
            browse.select(.folders)

        case "page.playlist":
            appSession.storeSession?.browse?.select(.playlist(params["list"]?.stringValue ?? ""))
            appSession.uiState.showLibrary()

        case "page.browse":
            let place: BrowseSelection = params["artist"]?.stringValue.map(BrowseSelection.artist) ?? params["album"]?.stringValue.map(BrowseSelection.album) ?? .allSongs
            appSession.storeSession?.browse?.select(place)
            appSession.uiState.showLibrary()

        // What a right click on a row of the list would offer.
        case "page.menu":
            let row = Int(params["row"]?.numberValue ?? 0)
            func tables(_ view: NSView) -> [NSTableView] { (view as? NSTableView).map { [$0] } ?? view.subviews.flatMap(tables) }
            let lists = NSApp.windows.filter(\.isVisible).compactMap(\.contentView).flatMap(tables).filter { $0.numberOfRows > row && $0.numberOfColumns == 1 }
            guard let list = lists.max(by: { $0.frame.width < $1.frame.width }), let cell = list.view(atColumn: 0, row: row, makeIfNecessary: false),
                  let window = cell.window else { throw DebugActionError("No such row on screen.") }
            let point = cell.convert(NSPoint(x: cell.bounds.midX, y: cell.bounds.midY), to: nil)
            guard let event = NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { break }
            var view = window.contentView?.hitTest(window.contentView?.superview?.convert(point, from: nil) ?? point), menu: NSMenu?
            while menu == nil, let current = view {
                menu = current.menu(for: event)
                view = current.superview
            }
            guard let menu else { throw DebugActionError("The row has no menu.") }
            menu.update()
            if let title = params["choose"]?.stringValue {
                guard let index = menu.items.firstIndex(where: { $0.title == title }) else { throw DebugActionError("Not in the menu.") }
                menu.performActionForItem(at: index)
            }
            return .object(["items": .array(menu.items.map { .string($0.title) })])

        case "page.search":
            appSession.storeSession?.browse?.folderSearchText = params["text"]?.stringValue ?? ""

        case "page.scroll":
            let lists = NSApp.windows.filter(\.isVisible).compactMap(\.contentView).flatMap(scrollViews)
                .sorted { ($0.documentView?.frame.height ?? 0) > ($1.documentView?.frame.height ?? 0) }
            let index = Int(params["list"]?.numberValue ?? 0)
            guard lists.indices.contains(index) else { throw DebugActionError("Nothing scrolls here.") }
            return await DebugScroll(lists[index], speed: params["speed"]?.numberValue ?? 3000,
                                     from: params["from"]?.numberValue ?? 0).run(seconds: params["seconds"]?.numberValue ?? 5)

        case "recording.sources", "recording.merge", "recording.separate", "recording.play":
            guard let session = appSession.storeSession else { throw DebugActionError("No library is open.") }
            let editor = StoreTrackEditor(session: session), id = try trackID(params)
            if action == "recording.merge" {
                guard let other = params["otherID"]?.stringValue else { throw DebugActionError("recording.merge needs otherID.") }
                try await editor.merge([id.uuidString, other])
            } else if action == "recording.play" {
                guard let version = params["versionID"]?.stringValue.flatMap(UUID.init(uuidString:)) else { throw DebugActionError("recording.play needs versionID.") }
                guard let coordinator = session.playback?.playbackCoordinator else { break }
                let tracks = await editor.playbackTracks([id])
                coordinator.playVersion(version, of: id) { coordinator.playTracks(tracks) }
            } else if action == "recording.separate" {
                try await editor.separate(id.uuidString)
            }
            let sources = try await editor.sources(of: id)
            func list(_ versions: [TrackVersion]) -> AutomationJSONValue { .array(versions.map { .string(String(describing: $0)) }) }
            return .object(["versions": list(sources.versions), "candidates": list(sources.candidates)])

        case "server.lyrics":
            guard let session = appSession.storeSession, let servers = session.servers else { throw DebugActionError("No library is open.") }
            let songs = try await session.read { try $0.trackIDs(scope: .all, sort: .title).value }
            var found = 0
            for song in songs where try await servers.fillLyrics(song) { found += 1 }
            return .object(["songs": .number(Double(songs.count)), "found": .number(Double(found))])

        case "server.verify": flow.accept(try await verified(params))

        case "server.add":
            guard let servers = appSession.storeSession?.servers else { throw DebugActionError("No library is open.") }
            try await servers.add(verified(params))

        case "server.remove":
            guard let session = appSession.storeSession, let servers = session.servers,
                  let server = try await session.read({ try $0.servers() }).first(where: { $0.displayName == params["name"]?.stringValue }) else {
                throw DebugActionError("No server of that name.")
            }
            try await servers.remove(server.id)

        case "server.create":
            guard let name = params["name"]?.stringValue, let folder = params["folder"]?.stringValue, flow.hasSources else {
                throw DebugActionError("server.create needs name, folder and a source.")
            }
            let made = try await appSession.createLibrary(
                mode: flow.libraryMode, in: URL(fileURLWithPath: folder, isDirectory: true), name: name,
                importing: flow.initialImportSelection, servers: flow.servers)
            guard case .created = made else { throw DebugActionError("There is a library already.") }
            flow.completeAndDismiss()

        case "server.remote":
            guard let session = appSession.storeSession, let id = try session.store?.servers().first?.id,
                  let plugin = session.playback?.playbackService.remoteSources[SourceInstanceID(id)]?.plugin else { throw DebugActionError("No server.") }
            return try await remote(plugin, params)

        case "server.edit":
            guard let session = appSession.storeSession, let id = try session.store?.servers().first?.id else { throw DebugActionError("No server.") }
            let writes = StoreLibraryWrites(session: session, uiState: appSession.uiState)
            let actions = LibraryTrackActions.store(session, uiState: appSession.uiState)
            switch params["op"]?.stringValue {
            case "make"?: _ = await writes.createPlaylist(name: params["name"]?.stringValue, server: id)
            case "delete"?: await writes.deletePlaylist(params["list"]?.stringValue ?? "")
            case "read"?: session.servers?.refresh(id, readsSongs: false)
            case let state?:
                guard let state = ManualLikeState(rawValue: state) else { throw DebugActionError("Unknown op.") }
                await actions.setLikeState?(state, try trackID(params))
            case nil: throw DebugActionError("Needs op.")
            }

        case "server.downloads": return try await downloads(appSession, params)

        case "server.state": break
        default: throw DebugActionError("Unknown page action \(action).")
        }
        return try await state(appSession)
    }

    private static func downloads(_ appSession: AppSessionHost, _ params: [String: AutomationJSONValue]) async throws -> AutomationJSONValue {
        guard let session = appSession.storeSession, let service = session.downloads else { throw DebugActionError("No library is open.") }
        let list = params["list"]?.stringValue ?? ""
        switch params["op"]?.stringValue {
        case "get"?: try await service.request([try trackID(params).uuidString])
        case "drop"?: try await service.remove([try trackID(params).uuidString])
        case "follow"?: try await service.follow(playlist: list, true)
        case "unfollow"?: try await service.follow(playlist: list, false)
        case "clear"?: for server in try await session.read({ try $0.servers() }) { try await session.write { try await $0.removeGoneServerSongs(server.id) } }
        case "cache"?:
            let limit = Int64(params["limit"]?.numberValue ?? 1024) << 20
            try await offMain { RemoteAudioFiles.shared.setCacheLimit(limit) }
        case "empty"?: try await offMain { RemoteAudioFiles.shared.clearCache() }
        case "read"?: for server in try await session.read({ try $0.servers() }) { session.servers?.refresh(server.id, readsSongs: true) }
        case "sync"?: AppSettings.shared.removesGoneServerSongs = params["on"]?.boolValue ?? false
        case "reasons"?: appSession.uiState.showSongProblems(.playback)
        default: break
        }
        return .object([
            "songs": .array(service.downloads.songs.map { song in
                .object(["title": .string(song.title), "file": song.fileName.map { .string($0) } ?? .null, "problem": song.problem.map { .string($0) } ?? .null,
                         "isGone": .boolean(song.isGone)])
            }),
            "playlists": .array(service.downloads.playlists.sorted().map { .string($0) }),
            "arriving": service.arriving.map { .string("\($0.trackID) \($0.received)/\($0.total)") } ?? .null,
            "waits": appSession.backgroundWorkScheduler.waitReason(for: .songDownloads, resources: [.network], priority: .upcoming).map { .string($0.rawValue) } ?? .null,
            "cache": .number(Double(try await offMain { RemoteAudioFiles.shared.cacheBytes })),
            "skipped": .array((appSession.uiState.skippedSongs?.songs ?? []).map { .string("\($0.title): \($0.reason)") }),
            "notice": appSession.uiState.sidebarNotice.map { .string($0.message) } ?? .null,
        ])
    }

    private static func remote(_ plugin: PluginInstance, _ params: [String: AutomationJSONValue]) async throws -> AutomationJSONValue {
        let item = params["item"]?.stringValue ?? "", list = params["list"]?.stringValue ?? ""
        let items = params["items"]?.stringValue?.split(separator: ",").map(String.init) ?? []
        switch params["op"]?.stringValue {
        case "like"?: try await plugin.run(.setFavorite, with: \.favorites) { try await $0.setFavorite(item, true) }
        case "unlike"?: try await plugin.run(.setFavorite, with: \.favorites) { try await $0.setFavorite(item, false) }
        case "set"?: try await plugin.run(.editPlaylist, with: \.playlistEditing) { try await $0.replaceTracks(items, inPlaylist: list) }
        case "make"?: _ = try await plugin.run(.editPlaylist, with: \.playlistEditing) { try await $0.createPlaylist(list, tracks: items) }
        case "delete"?: try await plugin.run(.editPlaylist, with: \.playlistEditing) { try await $0.deletePlaylist(list) }
        default: break
        }
        let likes = try await plugin.run(.readFavorites, with: \.favorites) { try await $0.favorites(from: 0) }.items.map(\.id)
        var songs: [SourceTrack] = [], next: Int? = 0
        while let offset = next, songs.count < 2000 {
            let page = try await plugin.run(.browse, with: \.catalog) { try await $0.tracks(matching: nil, from: offset) }
            songs += page.items
            next = page.next
        }
        var lists: [AutomationJSONValue] = []
        for list in try await plugin.run(.readPlaylists, with: \.playlists, { try await $0.playlists() }) {
            let held = try await plugin.run(.readPlaylists, with: \.playlists) { try await $0.tracks(inPlaylist: list.id) }
            lists.append(.object(["id": .string(list.id), "name": .string(list.title), "comment": .string(list.comment ?? ""), "revision": .string(list.revision ?? ""),
                                  "editable": .string(list.isEditable.map(String.init) ?? "?"), "items": .array(held.map { .string($0.id) })]))
        }
        return .object(["likes": .array(likes.map { .string($0) }), "playlists": .array(lists),
                        "plays": .object(Dictionary(songs.filter { $0.playCount > 0 }.map { ($0.id, .number(Double($0.playCount))) }) { first, _ in first })])
    }

    private static func scrollViews(in view: NSView) -> [NSScrollView] {
        ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
    }

    /// Glass is missing from these, and some pages come out blank.
    private static func snapshot(into folder: URL) throws -> [String] {
        try NSApp.windows.filter { $0.isVisible && $0.frame.height > 100 }.enumerated().compactMap { index, window in
            guard let view = window.contentView?.superview ?? window.contentView,
                  let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
            view.cacheDisplay(in: view.bounds, to: image)
            guard let data = image.representation(using: .png, properties: [:]) else { return nil }
            let name = "window-\(index).png"
            try data.write(to: folder.appendingPathComponent(name))
            return "\(name) \(window.title) \(Int(window.frame.width))x\(Int(window.frame.height))"
        }
    }

    private static func trackID(_ params: [String: AutomationJSONValue]) throws -> UUID {
        guard let id = params["trackID"]?.stringValue.flatMap(UUID.init(uuidString:)) else { throw DebugActionError("Needs trackID.") }
        return id
    }

    private static var serverType: MusicSourceType? { MusicPlugins.shared.sourceTypes.first { !$0.isLocalFiles } }

    private static func verified(_ params: [String: AutomationJSONValue]) async throws -> PendingServer {
        guard let server = params["server"]?.stringValue, let account = params["account"]?.stringValue,
              let type = serverType else {
            throw DebugActionError("Needs server and account.")
        }
        // A pretend server on this Mac needs no real password.
        let isLocal = URL(string: server)?.host() == "127.0.0.1"
        guard let service = params["service"]?.stringValue ?? (isLocal ? "" : nil) else { throw DebugActionError("Needs service.") }
        let draft = ServerDraft(pluginID: type.id)
        draft.address = server
        draft.account = account
        do {
            let password = service.isEmpty ? "local-test-only" : try await offMain { try DebugRemotePlayback.password(service: service, account: account) }
            return try await StoreServerService.verify(draft.record(), password: password)
        } catch { throw DebugActionError(ServerProblem(error).localizedDescription) }
    }

    private static func state(_ appSession: AppSessionHost) async throws -> AutomationJSONValue {
        guard let session = appSession.storeSession else { return .object(["library": .null]) }
        let found = try await session.read { (try $0.serverOverviews().value, try $0.librarySummary().value.tracks, try $0.sources().value.count) }
        return .object([
            "library": .string(session.info?.displayName ?? ""),
            "mode": .string(session.mode.rawValue),
            "tracks": .number(Double(found.1)),
            "localSources": .number(Double(found.2)),
            "servers": .array(found.0.map { item in
                let state = session.servers?.states[item.id]
                return .object([
                    "name": .string(item.server.displayName),
                    "songs": .number(Double(item.songs)),
                    "isBusy": .boolean(state?.isBusy ?? false),
                    "read": state?.songsRead.map { .number(Double($0)) } ?? .null,
                    "problem": state?.problem.map { .string($0.localizedDescription) } ?? .null,
                ])
            }),
        ])
    }
}

/// Moves a list once per display refresh and notes when each refresh came.
@MainActor
private final class DebugScroll: NSObject {
    private let list: NSScrollView
    private let speed: Double
    private var last: CFTimeInterval?
    private var gaps: [Double] = []
    private var refresh = 0.0

    init(_ list: NSScrollView, speed: Double, from: Double) {
        self.list = list
        self.speed = speed
        super.init()
        move(to: from * room)
    }

    private var room: Double { max(0, (list.documentView?.frame.height ?? 0) - list.contentView.bounds.height) }

    private func move(to y: Double) {
        list.contentView.scroll(to: NSPoint(x: list.contentView.bounds.minX, y: min(max(0, y), room)))
        list.reflectScrolledClipView(list.contentView)
    }

    func run(seconds: Double) async -> AutomationJSONValue {
        try? await Task.sleep(for: .seconds(1))
        let started = list.contentView.bounds.minY
        let link = list.displayLink(target: self, selector: #selector(step))
        link.add(to: .main, forMode: .common)
        try? await Task.sleep(for: .seconds(seconds))
        link.invalidate()
        let sorted = gaps.sorted()
        func at(_ part: Double) -> AutomationJSONValue { .number(sorted.isEmpty ? 0 : sorted[Int(Double(sorted.count - 1) * part)] * 1000) }
        return .object([
            "height": .number(room), "moved": .number(list.contentView.bounds.minY - started),
            "refreshMs": .number(refresh * 1000), "frames": .number(Double(gaps.count)),
            "medianMs": at(0.5), "p99Ms": at(0.99), "worstMs": at(1),
            "late": .number(Double(gaps.count { $0 > refresh * 1.5 })),
            "over50ms": .number(Double(gaps.count { $0 > 0.05 })),
        ])
    }

    @objc private func step(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        refresh = link.duration
        if let last {
            gaps.append(now - last)
            move(to: list.contentView.bounds.minY + speed * (now - last))
        }
        last = now
    }
}

#endif
