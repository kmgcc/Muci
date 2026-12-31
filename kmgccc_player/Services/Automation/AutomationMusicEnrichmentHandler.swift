import CryptoKit
import Foundation
import MuciLibraryStore
import MuciModels
import MuciPlayer
import PlayerAutomationProtocol

/// What music catalogs know about a song, and its motion artwork, through
/// the service the editor and the idle worker use. Candidate IDs stand for
/// results found here: a client's own media addresses never reach the
/// downloader.
@MainActor
final class AutomationMusicEnrichmentHandler {
    private struct Target {
        var query: MusicEnrichmentQuery
        /// A song of the library; nil for one an external player shows.
        var trackID: UUID?
    }

    private struct Candidate {
        var libraryID: UUID
        var target: Target
        var result: MusicEnrichmentResult
        var revision: String
        var expires: Date
    }

    private let sessionAccess: AutomationSessionAccess
    private var candidates: [String: Candidate] = [:]

    init(appSession: AppSessionHost?) {
        sessionAccess = AutomationSessionAccess(appSession: appSession)
    }

    func handle(_ request: AutomationRequest, grantedScopes: @escaping @MainActor () -> Set<AutomationScope>) async -> AutomationResponse {
        await sessionAccess.respond(request, grantedScopes: grantedScopes) { call in
            do {
                return AutomationJSONValue.object(try await answer(call))
            } catch let error as MotionVideoImportError {
                throw AutomationFailure(.invalidRequest, error.localizedDescription)
            } catch is CancellationError {
                throw AutomationFailure(.conflict, "The Library or target changed; retry against the active Library.", retryable: true)
            }
        }
    }

    private func answer(_ call: AutomationCall) async throws -> [String: AutomationJSONValue] {
        switch call.request.method {
        case AutomationMethod.enrichmentList: try await list(call)
        case AutomationMethod.enrichmentGet, AutomationMethod.motionArtworkGet: try await get(call)
        case AutomationMethod.enrichmentPatch: try await patch(call)
        case AutomationMethod.enrichmentRefresh: try await refresh(call)
        case AutomationMethod.completionStatus: try fields(try catalog(call).status)
        case AutomationMethod.completionControl: try await controlCompletion(call)
        case AutomationMethod.motionArtworkSearch: try await searchMotion(call)
        case AutomationMethod.motionArtworkApply: try await applyMotion(call)
        case AutomationMethod.motionArtworkImport: try await importMotion(call)
        case AutomationMethod.motionArtworkClear: try await clearMotion(call)
        default: throw AutomationFailure(.methodNotFound, "Unsupported automation method: \(call.request.method).")
        }
    }

    // MARK: Target

    private func service(_ call: AutomationCall) throws -> MusicEnrichmentService { try call.playback.cacheServices.musicEnrichmentService }

    private func target(_ call: AutomationCall) async throws -> Target {
        let trackID = try call.parameters.uuid("trackID"), key = try call.parameters.string("externalKey")
        guard trackID == nil || key == nil else { throw AutomationParameterError.invalidValue("trackID/externalKey") }
        if let trackID { return try await target(trackID, call) }
        let presentation = try call.playback.playbackCoordinator.presentation
        if let key {
            guard !key.isEmpty, !key.hasPrefix("track:") else { throw AutomationParameterError.invalidValue("externalKey") }
            if let saved = try await service(call).loadSnapshot(for: key) { return Target(query: saved.record.query, trackID: nil) }
            guard presentation.externalStableKey == key else { throw AutomationParameterError.missingResource("externalKey") }
        }
        if let track = presentation.localTrack, presentation.source == .local { return try await target(track.id, call) }
        guard presentation.hasTrack, let key = presentation.externalStableKey else {
            throw AutomationParameterError.missing("trackID or externalKey or current playback")
        }
        let query = presentation.musicEnrichment?.record.query ?? MusicEnrichmentQuery(
            key: key, title: presentation.externalRawTitle ?? presentation.title, artist: presentation.externalRawArtist ?? presentation.artist,
            album: presentation.externalRawAlbum ?? presentation.album ?? "", duration: presentation.duration, seedAttributes: presentation.externalMusicAttributes)
        return Target(query: query, trackID: nil)
    }

    private func target(_ id: UUID, _ call: AutomationCall) async throws -> Target {
        guard let track = try await call.session.read({ try $0.enrichmentTrack(id.uuidString) }) else { throw AutomationParameterError.missingResource("trackID") }
        return Target(query: LibraryMusicEnrichmentStore.query(track), trackID: id)
    }

    /// Changes with the song's names, what was found, and its artwork.
    private func revision(_ target: Target, _ snapshot: MusicEnrichmentSnapshot?) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = try encoder.encode(target.query)
        data += Data((snapshot.map { String($0.record.updatedAt.timeIntervalSince1970) } ?? "none").utf8)
        data += try encoder.encode(snapshot?.record.assets ?? [])
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func checked(_ target: Target, _ call: AutomationCall) async throws -> String {
        let revision = try revision(target, try await service(call).loadSnapshot(for: target.query))
        try call.expect(try call.parameters.string("expectedRevision"), is: revision)
        return revision
    }

    // MARK: Reading

    private func list(_ call: AutomationCall) async throws -> [String: AutomationJSONValue] {
        let offset = try call.parameters.integer("offset", default: 0), limit = try call.parameters.integer("limit", default: 20)
        guard offset >= 0, (1...100).contains(limit) else { throw AutomationParameterError.outOfRange("offset/limit") }
        let page = try await service(call).listRecords(offset: offset, limit: limit)
        return [
            "records": .array(page.records.map { record in
                .object([
                    "key": .string(record.query.key), "title": .string(record.query.title), "artist": .string(record.query.artist), "album": .string(record.query.album),
                    "updatedAt": .string(ISO8601DateFormatter().string(from: record.updatedAt)), "providers": .array(record.results.map { .string($0.source) }),
                    "motionKinds": .array(record.assets.map { .string($0.kind) }), "isUserSelected": .boolean(record.manualMotionSelection != nil),
                ])
            }),
            "offset": .number(Double(offset)), "nextOffset": page.nextOffset.map { .number(Double($0)) } ?? .null,
        ]
    }

    private func get(_ call: AutomationCall) async throws -> [String: AutomationJSONValue] {
        let parameters = call.parameters
        let includesLyrics = try parameters.boolean("includeLyrics", default: false), includesPaths = try parameters.boolean("includeFilePaths", default: false)
        let includesRaw = try parameters.boolean("includeRaw", default: false)
        if includesLyrics || includesRaw { try call.requireScope(.lyricsRead, message: "This projection requires \(AutomationScope.lyricsRead.rawValue).") }
        if includesPaths { try call.requireScope(.filesRead, message: "This projection requires \(AutomationScope.filesRead.rawValue).") }
        let target = try await target(call), snapshot = try await service(call).loadSnapshot(for: target.query)
        var result = try await payload(snapshot, target, call, includesPaths: includesPaths)
        if call.request.method == AutomationMethod.enrichmentGet, var record = snapshot?.record {
            func reduced(_ result: MusicEnrichmentResult) -> MusicEnrichmentResult {
                var result = result
                if !includesLyrics { result.lyricsTTML = nil; result.lyricsLocalizations = nil }
                if !includesRaw { result.resources = nil }
                return result
            }
            if let provider = try parameters.string("provider") { record.results = record.results.filter { $0.source == provider } }
            record.results = record.results.map(reduced)
            record.manualMotionSelection = record.manualMotionSelection.map(reduced)
            if !includesPaths {
                record.assets = []
                record.query.storedMotionArtwork = nil
            }
            result["record"] = try Self.json(record)
            result["attributes"] = try Self.json(snapshot?.attributes ?? [:])
            result["attributeSources"] = try Self.json(snapshot?.record.attributeSources ?? [:])
        }
        let presentation = try call.playback.playbackCoordinator.presentation
        if presentation.musicEnrichment?.record.query.key == target.query.key || presentation.externalStableKey == target.query.key {
            result["adoptedSources"] = try Self.json(presentation.metadataSources)
            result["currentDisplay"] = .object([
                "title": .string(presentation.title), "artist": .string(presentation.artist), "album": .string(presentation.album ?? ""),
            ])
        }
        return result
    }

    private func payload(_ snapshot: MusicEnrichmentSnapshot?, _ target: Target, _ call: AutomationCall, includesPaths: Bool = false) async throws
        -> [String: AutomationJSONValue] {
        // A library song's motion artwork is in the library; an external
        // one's in the cache.
        let root = target.trackID == nil ? try call.playback.cacheServices.storageLocations.paths.musicEnrichmentRootURL : call.session.context.rootURL
        let assets = snapshot?.record.assets ?? []
        let values = try await offMain {
            assets.map { asset -> AutomationJSONValue in
                let url = root.appendingPathComponent(asset.relativePath)
                var item: [String: AutomationJSONValue] = [
                    "kind": .string(asset.kind), "sourceURL": .string(asset.sourceURL), "available": .boolean(FileManager.default.fileExists(atPath: url.path)),
                    "startTime": .number(asset.startTime), "duration": .number(asset.duration),
                ]
                if let width = asset.width { item["width"] = .number(Double(width)) }
                if let height = asset.height { item["height"] = .number(Double(height)) }
                if includesPaths { item["filePath"] = .string(url.path) }
                return .object(item)
            }
        }
        let isChosen = snapshot?.record.manualMotionSelection != nil, album = snapshot?.record.albumMotionIdentity
        return [
            "key": .string(target.query.key), "found": .boolean(snapshot != nil), "revision": .string(try revision(target, snapshot)), "assets": .array(values),
            "isUserSelected": .boolean(isChosen), "scope": .string(isChosen ? "trackOverride" : (album == nil ? "none" : "album")),
            "albumIdentity": album.map(AutomationJSONValue.string) ?? .null,
            "providers": .array((snapshot?.record.results ?? []).map { .string($0.source) }),
        ]
    }

    // MARK: Changing

    private func preview(_ target: Target, _ revision: String, _ extra: [String: AutomationJSONValue] = [:]) -> [String: AutomationJSONValue] {
        ["dryRun": .boolean(true), "key": .string(target.query.key), "revision": .string(revision)].merging(extra) { $1 }
    }

    private func patch(_ call: AutomationCall) async throws -> [String: AutomationJSONValue] {
        let target = try await target(call), revision = try await checked(target, call)
        let values = try call.parameters.object("fields") ?? [:]
        let cleared = try call.parameters.array("clearFields").map { value -> String in
            guard case .string(let key) = value, !key.isEmpty else { throw AutomationParameterError.invalidValue("clearFields") }
            return key
        }
        guard (1...200).contains(values.count + cleared.count), values.keys.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw AutomationParameterError.invalidValue("fields/clearFields")
        }
        if try call.dryRun() { return preview(target, revision, ["fields": .object(values), "clearFields": .array(cleared.map(AutomationJSONValue.string))]) }
        let overrides = try JSONDecoder().decode([String: MusicMetadataValue].self, from: JSONEncoder().encode(values))
        let snapshot = try await service(call).patchAttributes(fields: overrides, clearFields: cleared, for: target.query)
        var result = try await payload(snapshot, target, call)
        result["attributes"] = try Self.json(snapshot.attributes)
        return result
    }

    private func refresh(_ call: AutomationCall) async throws -> [String: AutomationJSONValue] {
        let target = try await target(call)
        if try call.dryRun() { return ["dryRun": .boolean(true), "query": try Self.json(target.query)] }
        let snapshot = try await service(call).completeIndependently(
            query: target.query, force: try call.parameters.boolean("force", default: false), includeMotion: try call.parameters.boolean("includeMotion", default: true))
        return try await payload(snapshot, target, call)
    }

    // MARK: Motion artwork

    private func searchMotion(_ call: AutomationCall) async throws -> [String: AutomationJSONValue] {
        let parameters = call.parameters, target = try await target(call), limit = try parameters.integer("limit", default: 6)
        var query = target.query
        if let value = try parameters.string("title") { query.title = value }
        if let value = try parameters.string("artist") { query.artist = value }
        if let value = try parameters.string("album") { query.album = value }
        guard (1...6).contains(limit), !query.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AutomationParameterError.invalidValue("title/limit") }
        // Other names are a search by hand, not a lookup of this very song.
        if (query.title, query.artist, query.album) != (target.query.title, target.query.artist, target.query.album) {
            query.appleSongID = nil; query.appleAlbumID = nil; query.isrc = nil
        }
        let revision = try revision(target, try await service(call).loadSnapshot(for: target.query))
        let found = try await service(call).searchMotionCandidates(query: query)
        candidates = candidates.filter { $0.value.expires > Date() }
        if candidates.count > 64 { candidates.removeAll() }
        let offered = try found.prefix(limit).map { original -> AutomationJSONValue in
            var result = original
            result.resources = nil
            result.lyricsTTML = nil
            result.lyricsLocalizations = nil
            result.attributes = result.attributes?.filter { ["name", "artistName", "albumName", "releaseDate", "artwork", "url"].contains($0.key) }
            let id = UUID().uuidString
            candidates[id] = Candidate(libraryID: call.libraryID, target: target, result: result, revision: revision, expires: Date().addingTimeInterval(600))
            return .object(["candidateID": .string(id), "candidate": try Self.json(result)])
        }
        return ["key": .string(target.query.key), "revision": .string(revision), "candidates": .array(offered)]
    }

    private func applyMotion(_ call: AutomationCall) async throws -> [String: AutomationJSONValue] {
        candidates = candidates.filter { $0.value.expires > Date() }
        guard let candidate = candidates[try call.parameters.string("candidateID", required: true)!], candidate.libraryID == call.libraryID else {
            throw AutomationParameterError.missingResource("candidateID")
        }
        var target = candidate.target
        if let id = target.trackID {
            target = try await self.target(id, call)
        } else if let saved = try await service(call).loadSnapshot(for: target.query.key) {
            target.query = saved.record.query
        }
        let revision = try await checked(target, call)
        try call.expect(candidate.revision, is: revision)
        if try call.dryRun() { return preview(target, revision, ["candidate": try Self.json(candidate.result)]) }
        return try await payload(try await service(call).selectMotion(candidate.result, for: target.query), target, call)
    }

    private func importMotion(_ call: AutomationCall) async throws -> [String: AutomationJSONValue] {
        let target = try await target(call), revision = try await checked(target, call), path = try call.parameters.string("filePath", required: true)!
        guard path.hasPrefix("/") else { throw AutomationParameterError.invalidValue("filePath") }
        let url = URL(fileURLWithPath: path), isAccessed = url.startAccessingSecurityScopedResource()
        defer { if isAccessed { url.stopAccessingSecurityScopedResource() } }
        if try call.dryRun() {
            let video = try await service(call).validateMotionVideo(from: url)
            return preview(target, revision, ["duration": .number(video.duration), "width": .number(Double(video.width)), "height": .number(Double(video.height))])
        }
        return try await payload(try await service(call).importMotionVideo(from: url, for: target.query), target, call)
    }

    private func clearMotion(_ call: AutomationCall) async throws -> [String: AutomationJSONValue] {
        let target = try await target(call), revision = try await checked(target, call)
        if try call.dryRun() { return preview(target, revision) }
        let snapshot = try await service(call).clearMotion(for: target.query, resumeAutomatic: try call.parameters.boolean("resumeAutomatic", default: false))
        return try await payload(snapshot, target, call)
    }

    // MARK: Completion

    private func catalog(_ call: AutomationCall) throws -> StoreCatalogCompletion {
        guard let catalog = call.session.work?.catalog else { throw StoreLibrarySessionError.closed }
        return catalog
    }

    private func controlCompletion(_ call: AutomationCall) async throws -> [String: AutomationJSONValue] {
        let catalog = try catalog(call), action = try call.parameters.string("action", required: true)!
        let ids = try call.parameters.uuidArray("trackIDs", allowEmpty: true).map(\.uuidString)
        guard ["enqueue", "pause", "resume", "retry"].contains(action), action == "enqueue" || ids.isEmpty else { throw AutomationParameterError.invalidValue("action/trackIDs") }
        let known = try await call.session.read { try $0.existingTrackIDs(ids) }
        guard ids.allSatisfy(known.contains) else { throw AutomationParameterError.missingResource("trackIDs") }
        let force = try call.parameters.boolean("force", default: false)
        if try call.dryRun() { return ["dryRun": .boolean(true), "action": .string(action), "status": try Self.json(catalog.status)] }
        switch action {
        case "pause": catalog.setPaused(true)
        case "resume": catalog.setPaused(false)
        case "retry": try await catalog.retryFailures()
        default: try await catalog.enqueue(ids.isEmpty ? nil : ids, force: force)
        }
        return try fields(catalog.status)
    }

    private func fields(_ status: MusicCompletionStatus) throws -> [String: AutomationJSONValue] {
        guard case .object(let fields) = try Self.json(status) else { return [:] }
        return fields
    }

    private static func json<T: Encodable>(_ value: T) throws -> AutomationJSONValue {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try JSONDecoder().decode(AutomationJSONValue.self, from: encoder.encode(value))
    }
}
