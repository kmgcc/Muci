import Foundation
import MuciLibraryStore
import MuciPlayer
import PlayerAutomationProtocol

/// Playlists and what is in them. Songs and files stay whatever happens to
/// a playlist.
@MainActor
struct AutomationPlaylistHandler {
    private typealias Queries = AutomationLibraryQueries

    private let sessionAccess: AutomationSessionAccess
    private let selectionStore: AutomationSelectionStore

    init(appSession: AppSessionHost?, selectionStore: AutomationSelectionStore) {
        sessionAccess = AutomationSessionAccess(appSession: appSession)
        self.selectionStore = selectionStore
    }

    func handle(_ request: AutomationRequest, grantedScopes: @escaping @MainActor () -> Set<AutomationScope>) async -> AutomationResponse {
        await sessionAccess.respond(request, grantedScopes: grantedScopes) { call in
            switch request.method {
            case AutomationMethod.playlistList: try await list(call)
            case AutomationMethod.playlistGet: try await get(call)
            case AutomationMethod.playlistCreate: try await create(call)
            case AutomationMethod.playlistRename: try await rename(call)
            case AutomationMethod.playlistDelete: try await delete(call)
            case AutomationMethod.playlistAddTracks: try await add(call, try call.parameters.uuidArray("trackIDs", required: true, maximumCount: 10_000))
            case AutomationMethod.playlistAddSelection: try await addSelection(call)
            case AutomationMethod.playlistRemoveTracks: try await remove(call)
            case AutomationMethod.playlistReplaceTracks, AutomationMethod.playlistReorder: try await replace(call)
            case AutomationMethod.playlistDiff: try await diff(call)
            case AutomationMethod.playlistExport: try await export(call)
            case AutomationMethod.playlistImport: try await importList(call)
            default: throw AutomationFailure(.methodNotFound, "Unsupported automation method: \(request.method).")
            }
        }
    }

    // MARK: Reading

    private func list(_ call: AutomationCall) async throws -> AutomationPlaylistListResult {
        guard AutomationResponseSupport.isEmptyParameters(call.request.params) else { throw AutomationParameterError.unknown(Array(call.parameters.values.keys)) }
        return AutomationPlaylistListResult(playlists: try await call.session.read { try $0.playlistRecords().value }.map(Queries.summary))
    }

    private func get(_ call: AutomationCall) async throws -> AutomationPlaylistDetailResult {
        let playlist = try await playlist(call)
        let sources = try await call.session.read { try $0.sources().value }
        return AutomationPlaylistDetailResult(
            playlist: Queries.summary(playlist), trackIDs: try await members(of: playlist, call),
            bindings: sources.flatMap(Queries.bindings).filter { $0.playlistID == Queries.uuid(playlist.id) })
    }

    private func diff(_ call: AutomationCall) async throws -> AutomationPlaylistDiffResult {
        let parameters = call.parameters, ids = try parameters.uuidArray("playlistIDs", required: true)
        guard (2...100).contains(ids.count), Set(ids).count == ids.count else { throw AutomationParameterError.invalidValue("playlistIDs") }
        let operation = try parameters.string("operation", required: true)!
        guard ["union", "intersection", "difference"].contains(operation) else { throw AutomationParameterError.invalidValue("operation") }
        let limit = try parameters.integer("limit", default: 100), offset = try parameters.integer("offset", default: 0)
        guard (1...500).contains(limit), offset >= 0 else { throw AutomationParameterError.outOfRange("limit/offset") }
        return try await call.session.read { store in
            let keys = ids.map(\.uuidString), records = Dictionary(uniqueKeysWithValues: try store.playlistRecords(keys).value.map { ($0.id, $0) })
            guard keys.allSatisfy({ records[$0] != nil }) else { throw AutomationParameterError.missingResource("playlistIDs") }
            let lists = try keys.map { try store.playlistTrackIDs($0) }, sets = lists.map(Set.init)
            let found: [String]
            switch operation {
            case "union":
                var seen: Set<String> = []
                found = lists.flatMap { $0 }.filter { seen.insert($0).inserted }
            case "intersection": found = lists[0].filter { id in sets.dropFirst().allSatisfy { $0.contains(id) } }
            default: found = lists[0].filter { id in !sets.dropFirst().contains { $0.contains(id) } }
            }
            return AutomationPlaylistDiffResult(
                operation: operation, inputPlaylistIDs: ids, trackIDs: found.dropFirst(offset).prefix(limit).map(Queries.uuid), total: found.count,
                revision: keys.compactMap { records[$0].map { AutomationRevision.token($0.revision) } }.joined(separator: ":"))
        }
    }

    private func export(_ call: AutomationCall) async throws -> AutomationPlaylistExportResult {
        let playlist = try await playlist(call), includesPaths = try call.parameters.boolean("includePaths", default: false)
        guard !includesPaths || call.grantedScopes().contains(.filesRead) else {
            throw AutomationFailure(.authorizationRequired, "Absolute file paths require the files.read scope.")
        }
        let access = AutomationFileAccess(call.session)
        return try await call.session.read { store in
            let tracks = try store.trackRecords(store.playlistTrackIDs(playlist.id)).value
            var rows = ["#EXTM3U"], paths = 0
            for track in tracks {
                rows.append("#EXTINF:\(max(0, track.durationMs / 1000)),\([track.artist, track.title].filter { !$0.isEmpty }.joined(separator: " - "))")
                if includesPaths, let url = access.url(of: track) {
                    rows.append(url.absoluteString)
                    paths += 1
                } else {
                    rows.append("player-track://\(track.id)")
                }
            }
            return AutomationPlaylistExportResult(playlist: Queries.summary(playlist), m3uText: rows.joined(separator: "\n") + "\n", exportedTrackCount: tracks.count,
                                                  filePathEntryCount: paths)
        }
    }

    // MARK: Writing

    private func playlist(_ call: AutomationCall, key: String = "playlistID") async throws -> PlaylistRecord {
        let id = try call.parameters.uuid(key, required: true)!
        guard let playlist = try await call.session.read({ try $0.playlistRecords([id.uuidString]).value.first }) else { throw AutomationParameterError.missingResource(key) }
        return playlist
    }

    /// The playlist as the client saw it.
    private func expected(_ call: AutomationCall, key: String = "playlistID") async throws -> PlaylistRecord {
        let playlist = try await playlist(call, key: key)
        try call.expect(try call.parameters.string("expectedRevision"), is: AutomationRevision.token(playlist.revision), message: "The playlist changed since it was queried.")
        return playlist
    }

    private func members(of playlist: PlaylistRecord, _ call: AutomationCall) async throws -> [UUID] {
        try await call.session.read { try $0.playlistTrackIDs(playlist.id) }.map(Queries.uuid)
    }

    private func requireKnown(_ ids: [UUID], _ call: AutomationCall) async throws {
        let known = try await call.session.read { try $0.existingTrackIDs(ids.map(\.uuidString)) }, missing = ids.filter { !known.contains($0.uuidString) }
        guard missing.isEmpty else {
            throw AutomationFailure(.invalidRequest, "One or more requested tracks are not in the active library.",
                                    details: .object(["missingTrackIDs": .array(missing.map { .string($0.uuidString) })]))
        }
    }

    /// Runs one command on the playlist, unless it changed since it was read.
    private func write(_ playlist: PlaylistRecord, _ call: AutomationCall, _ body: @escaping @Sendable (LibraryStore) async throws -> Void) async throws -> PlaylistRecord? {
        let revision = LibraryRevision(.playlist, playlist.id, playlist.revision)
        try await call.session.write { store in try await store.expecting([revision]) { try await body(store) } }
        return try await call.session.read { try $0.playlistRecords([playlist.id]).value.first }
    }

    private func result(_ call: AutomationCall, applied: Bool = false, dryRun: Bool = false, _ playlist: PlaylistRecord?, requested: [UUID] = [], changed: [UUID] = [],
                        skipped: [UUID] = [], _ message: String) -> AutomationPlaylistMutationResult {
        AutomationPlaylistMutationResult(operation: call.request.method, applied: applied, dryRun: dryRun, playlist: playlist.map(Queries.summary),
                                         requestedTrackIDs: requested, changedTrackIDs: changed, skippedTrackIDs: skipped, message: message)
    }

    private func name(_ call: AutomationCall) throws -> String {
        let name = try call.parameters.string("name", required: true)!.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...255).contains(name.count) else { throw AutomationParameterError.outOfRange("name") }
        return name
    }

    private func create(_ call: AutomationCall) async throws -> AutomationPlaylistMutationResult {
        let name = try name(call)
        guard try !call.dryRun() else { return result(call, dryRun: true, nil, "Preview only. Set dryRun=false to create the playlist.") }
        let id = try await call.session.write { try await $0.createPlaylist(name: name) }
        return result(call, applied: true, try await call.session.read { try $0.playlistRecords([id]).value.first }, "Playlist created.")
    }

    private func rename(_ call: AutomationCall) async throws -> AutomationPlaylistMutationResult {
        let name = try name(call), description = try call.parameters.string("description"), playlist = try await expected(call)
        guard try !call.dryRun() else { return result(call, dryRun: true, playlist, "Preview only. Set dryRun=false to rename the playlist.") }
        let updated = try await write(playlist, call) { _ = try await $0.updatePlaylist(playlist.id, name: name, description: description) }
        return result(call, applied: true, updated, "Playlist renamed.")
    }

    private func delete(_ call: AutomationCall) async throws -> AutomationPlaylistMutationResult {
        let playlist = try await expected(call, key: "id")
        guard try !call.dryRun() else { return result(call, dryRun: true, playlist, "Preview only. This removes the playlist membership but retains Tracks and files.") }
        try await call.confirmed(
            details: .object(["playlistID": .string(playlist.id), "trackCount": .number(Double(playlist.trackCount))]),
            title: "删除播放列表？", text: "将删除“\(playlist.name)”及其 \(playlist.trackCount) 首歌曲的排列，歌曲和音频文件会保留。")
        _ = try await write(playlist, call) { try await $0.deletePlaylist(playlist.id) }
        call.session.browse?.forget([.playlist(playlist.id)])
        return result(call, applied: true, nil, "Playlist deleted; library Tracks and files were retained.")
    }

    private func add(_ call: AutomationCall, _ ids: [UUID]) async throws -> AutomationPlaylistMutationResult {
        try await requireKnown(ids, call)
        let playlist = try await expected(call), present = Set(try await members(of: playlist, call))
        let changed = ids.filter { !present.contains($0) }, skipped = ids.filter(present.contains)
        guard try !call.dryRun() else {
            return result(call, dryRun: true, playlist, requested: ids, changed: changed, skipped: skipped, "Preview only. Set dryRun=false to apply.")
        }
        guard !changed.isEmpty else { return result(call, playlist, requested: ids, skipped: skipped, "No playlist membership changes were needed.") }
        let keys = changed.map(\.uuidString)
        let updated = try await write(playlist, call) { _ = try await $0.addTracks(keys, toPlaylist: playlist.id) }
        return result(call, applied: true, updated, requested: ids, changed: changed, skipped: skipped, "Playlist membership updated; library Tracks were reused.")
    }

    private func addSelection(_ call: AutomationCall) async throws -> AutomationPlaylistSelectionMutationResult {
        let snapshot = try call.selection(in: try call.selections(selectionStore))
        let resolved = try await call.session.read { try Queries.resolve(snapshot, in: $0) }
        try call.expect(try call.parameters.string("expectedSelectionRevision"), is: resolved.summary.revision, message: "The saved selection changed after it was read.")
        return AutomationPlaylistSelectionMutationResult(selectionID: snapshot.summary.id, selectionRevision: resolved.summary.revision,
                                                         mutation: try await add(call, resolved.trackIDs))
    }

    private func remove(_ call: AutomationCall) async throws -> AutomationPlaylistMutationResult {
        let ids = try call.parameters.uuidArray("trackIDs", required: true, maximumCount: 10_000)
        try await requireKnown(ids, call)
        let playlist = try await expected(call), present = Set(try await members(of: playlist, call))
        let changed = ids.filter(present.contains), skipped = ids.filter { !present.contains($0) }
        guard try !call.dryRun() else {
            return result(call, dryRun: true, playlist, requested: ids, changed: changed, skipped: skipped, "Preview only. Set dryRun=false to apply.")
        }
        guard !changed.isEmpty else { return result(call, playlist, requested: ids, skipped: skipped, "No playlist membership changes were needed.") }
        let keys = changed.map(\.uuidString)
        let updated = try await write(playlist, call) { _ = try await $0.removeFromPlaylist(playlist.id, trackIDs: keys) }
        return result(call, applied: true, updated, requested: ids, changed: changed, skipped: skipped, "Playlist membership updated; library Tracks and files were retained.")
    }

    private func replace(_ call: AutomationCall) async throws -> AutomationPlaylistMutationResult {
        let ids = try call.parameters.uuidArray("trackIDs", required: true, allowEmpty: true), playlist = try await expected(call)
        if call.request.method == AutomationMethod.playlistReorder, Set(ids) != Set(try await members(of: playlist, call)) {
            throw AutomationParameterError.invalidValue("trackIDs")
        }
        try await requireKnown(ids, call)
        guard try !call.dryRun() else {
            return result(call, dryRun: true, playlist, requested: ids, changed: ids, "Preview only. Set dryRun=false to apply the ordered membership.")
        }
        let keys = ids.map(\.uuidString)
        let updated = try await write(playlist, call) { _ = try await $0.replacePlaylistTracks(playlist.id, with: keys) }
        return result(call, applied: true, updated, requested: ids, changed: ids, "Playlist membership order updated; no files were imported or deleted.")
    }

    private func importList(_ call: AutomationCall) async throws -> AutomationPlaylistImportResult {
        let parameters = call.parameters, text = try parameters.string("m3uText", required: true)!, operation = try parameters.string("operation") ?? "append"
        guard text.utf8.count <= 5_000_000 else { throw AutomationParameterError.outOfRange("m3uText") }
        guard ["append", "replace"].contains(operation) else { throw AutomationParameterError.invalidValue("operation") }
        let playlist = try await expected(call), dryRun = try call.dryRun(), access = AutomationFileAccess(call.session)
        let current = try await members(of: playlist, call)
        let (matched, unmatched) = try await call.session.read { store in
            let entries = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
            guard entries.count <= 10_000 else { throw AutomationParameterError.outOfRange("m3uText") }
            let tracks = try store.trackRecords(store.trackIDs(matching: .all([])).value).value, known = Set(tracks.map(\.id))
            var byPath: [String: String] = [:]
            for track in tracks {
                if let path = access.url(of: track)?.path, byPath[path] == nil { byPath[path] = track.id }
                for managed in track.locations.compactMap(\.managedPath) { byPath["Media/" + managed] = track.id }
            }
            var matched: [UUID] = [], unmatched: [String] = []
            for entry in entries {
                let url = URL(string: entry)
                if let url, url.scheme == "player-track", let id = UUID(uuidString: url.host ?? url.path), known.contains(id.uuidString) {
                    matched.append(id)
                    continue
                }
                let path = url.flatMap { $0.isFileURL ? $0.path : nil } ?? entry.removingPercentEncoding ?? entry
                if let id = byPath[path] ?? byPath[URL(fileURLWithPath: path).standardizedFileURL.path] { matched.append(Queries.uuid(id)) } else { unmatched.append(entry) }
            }
            return (matched, unmatched)
        }
        var seen: Set<UUID> = []
        let wanted = ((operation == "append" ? current : []) + matched).filter { seen.insert($0).inserted }
        func result(_ playlist: PlaylistRecord, applied: Bool) -> AutomationPlaylistImportResult {
            AutomationPlaylistImportResult(playlist: Queries.summary(playlist), operation: operation, applied: applied, dryRun: dryRun, matchedTrackIDs: matched,
                                           unmatchedEntries: unmatched)
        }
        guard !dryRun, wanted != current else { return result(playlist, applied: false) }
        let keys = wanted.map(\.uuidString)
        let updated = try await write(playlist, call) { _ = try await $0.replacePlaylistTracks(playlist.id, with: keys) }
        return result(updated ?? playlist, applied: true)
    }
}
