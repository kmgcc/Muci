import Foundation
import MuciFoundation
import MuciLibraryStore
import MuciMetadata
import MuciModels
import MuciPlayer
import PlayerAutomationProtocol

/// What the library says about songs, artists, albums and playlists, and the
/// tags inside the audio files. Everything written here is the user's own
/// value, as an edit in the window would be.
@MainActor
struct AutomationMetadataHandler {
    private typealias Queries = AutomationLibraryQueries
    private typealias Patch = AutomationMetadataPatch

    private let sessionAccess: AutomationSessionAccess

    init(appSession: AppSessionHost?) {
        sessionAccess = AutomationSessionAccess(appSession: appSession)
    }

    func handle(_ request: AutomationRequest, grantedScopes: @escaping @MainActor () -> Set<AutomationScope>) async -> AutomationResponse {
        await sessionAccess.respond(request, grantedScopes: grantedScopes) { call in
            switch request.method {
            case AutomationMethod.metadataGet: try await get(call)
            case AutomationMethod.metadataEmbeddedGet: try await embeddedTags(call)
            case AutomationMethod.metadataEmbeddedPatch: try await patchEmbeddedTags(call)
            case AutomationMethod.metadataExport: try await export(call)
            case AutomationMethod.metadataImport: try await importDocument(call)
            case AutomationMethod.metadataSearch: try await search(call)
            case AutomationMethod.metadataApplyCandidate: try await applyCandidate(call)
            case AutomationMethod.metadataPatch: try await patch(call)
            case AutomationMethod.metadataReleaseRetained: try await releaseRetained(call)
            default: throw AutomationFailure(.methodNotFound, "Unsupported automation method: \(request.method).")
            }
        }
    }

    // MARK: Reading

    private nonisolated static func albums(_ records: [AlbumRecord], in store: LibraryStore) throws -> [AutomationAlbumMetadata] {
        let tracks = try store.trackIDs(matching: .any(records.map { .album($0.id) })).value
        let loudness = StoreLoudnessPlanner.judgements(try store.loudnessInputs(tracks).value)
        return records.map { Queries.metadata($0, loudness: loudness[$0.id]) }
    }

    private func get(_ call: AutomationCall) async throws -> any Encodable & Sendable {
        let parameters = call.parameters, session = call.session
        let type = try parameters.string("entityType")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let query = try parameters.string("query")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let limit = try parameters.integer("limit", default: 100), offset = try parameters.integer("offset", default: 0)
        guard (1...500).contains(limit), offset >= 0 else { throw AutomationParameterError.outOfRange("limit/offset") }
        var ids = try parameters.uuidArray("trackIDs")
        if let id = try parameters.uuid("trackID") { ids.append(id) }
        let entity = try await call.entity(tracks: false)
        if let type {
            guard ["artist", "album", "playlist"].contains(type), ids.isEmpty, entity == nil else { throw AutomationParameterError.invalidValue("entityType") }
            return try await session.read { try Self.collection(type, containing: query, offset: offset, limit: limit, in: $0) }
        }
        guard query.isEmpty, limit == 100, offset == 0 else { throw AutomationParameterError.invalidValue("query/limit/offset") }
        guard ids.isEmpty || entity == nil else { throw AutomationParameterError.invalidValue("trackID/artistID/albumKey/playlistID") }
        switch entity {
        case .artist(let artist)?:
            return AutomationMetadataGetResult(artists: [Queries.metadata(artist)], total: 1, revision: AutomationRevision.token(artist.revision))
        case .album(let album)?:
            let albums = try await session.read { try Self.albums([album], in: $0) }
            return AutomationMetadataGetResult(albums: albums, total: 1, revision: AutomationRevision.token(album.revision))
        case .playlist(let playlist)?:
            return AutomationMetadataGetResult(playlists: [Queries.summary(playlist)], total: 1, revision: AutomationRevision.token(playlist.revision))
        case .track?, nil: break
        }
        ids = Array(Set(ids)).sorted { $0.uuidString < $1.uuidString }
        guard !ids.isEmpty else { throw AutomationParameterError.missing("trackID or trackIDs") }
        let tracks = try await call.records(ids)
        // One song's own revision guards its next write; several have theirs in `metadata.export`.
        let isSingle = tracks.count == 1 && parameters.values["trackIDs"] == nil
        let revision = isSingle ? AutomationRevision.token(tracks[0].revision) : try await session.read { try Queries.libraryRevision($0) }
        let includesPath = call.grantedScopes().contains(.filesRead), root = session.context.rootURL
        return AutomationLibraryTracksResult(tracks: tracks.map { Queries.summary($0, root: root, includesPath: includesPath) }, total: tracks.count, offset: 0,
                                             limit: tracks.count, revision: revision)
    }

    private nonisolated static func collection(_ type: String, containing query: String, offset: Int, limit: Int, in store: LibraryStore) throws -> AutomationMetadataGetResult {
        func next(_ count: Int, of total: Int) -> Int? { offset + count < total ? offset + count : nil }
        switch type {
        case "artist":
            let page = try store.artistRecords(containing: query, offset: offset, limit: limit).value
            return AutomationMetadataGetResult(artists: page.records.map(Queries.metadata), total: page.total, offset: offset, limit: limit,
                                               nextOffset: next(page.records.count, of: page.total), revision: AutomationRevision.token(page.revision))
        case "album":
            let page = try store.albumRecords(containing: query, offset: offset, limit: limit).value
            return AutomationMetadataGetResult(albums: try albums(page.records, in: store), total: page.total, offset: offset, limit: limit,
                                               nextOffset: next(page.records.count, of: page.total), revision: AutomationRevision.token(page.revision))
        default:
            let all = try store.playlistRecords().value
            let found = query.isEmpty ? all : all.filter { $0.name.localizedCaseInsensitiveContains(query) || ($0.description ?? "").localizedCaseInsensitiveContains(query) }
            let page = found.dropFirst(offset).prefix(limit)
            return AutomationMetadataGetResult(playlists: page.map(Queries.summary), total: found.count, offset: offset, limit: limit,
                                               nextOffset: next(page.count, of: found.count), revision: AutomationRevision.token(all.map(\.revision).max() ?? 0))
        }
    }

    // MARK: Tags in the files

    private func tagTargets(_ call: AutomationCall) async throws -> [TrackRecord] {
        var ids = try call.parameters.uuidArray("trackIDs", maximumCount: 100)
        if let id = try call.parameters.uuid("trackID") {
            guard ids.isEmpty else { throw AutomationParameterError.invalidValue("trackID/trackIDs") }
            ids = [id]
        }
        guard !ids.isEmpty, Set(ids).count == ids.count else { throw AutomationParameterError.missing("trackID or trackIDs") }
        return try await call.records(ids)
    }

    private nonisolated static func tag(_ track: TrackRecord, _ url: URL?, isWritable: Bool = false, values: [String: String] = [:], _ status: String,
                                        _ message: String? = nil) -> AutomationEmbeddedTagTrack {
        AutomationEmbeddedTagTrack(id: Queries.uuid(track.id), fileName: url?.lastPathComponent ?? "", format: url?.pathExtension.lowercased() ?? "",
                                   supportedForWrite: isWritable, trackRevision: AutomationRevision.token(track.revision), values: values, status: status, message: message)
    }

    private nonisolated static func values(_ tags: MP3EmbeddedTagService.TagValues) -> [String: String] {
        MP3EmbeddedTagService.supportedFields.subtracting(["comment", "lyrics"]).reduce(into: [:]) { result, field in
            if let value = tags[field] { result[field] = String(value.prefix(16_384)) }
        }
    }

    @concurrent
    private nonisolated static func readTags(_ track: TrackRecord, _ access: AutomationFileAccess) async -> AutomationEmbeddedTagTrack {
        guard let url = try? access.audioFile(of: track) else { return tag(track, nil, "unavailable", "The active audio file is unavailable or not authorized.") }
        guard url.pathExtension.lowercased() != "mp3" else {
            do {
                let values = Self.values(try MP3EmbeddedTagService.read(from: url))
                return tag(track, url, isWritable: true, values: values, values.isEmpty ? "empty" : "read", values.isEmpty ? "No supported ID3 values were found." : nil)
            } catch {
                return tag(track, url, "unsupported", MP3EmbeddedTagService.publicMessage(for: error))
            }
        }
        let fields = await ImportMetadataExtractor.extractMetadata(from: url).tagFields
        let values = ["title": fields.title, "artist": fields.artist, "album": fields.album, "albumArtist": fields.albumArtist, "year": fields.releaseYear.map(String.init)]
            .compactMapValues { $0 }
        return tag(track, url, values: values, values.isEmpty ? "empty" : "read",
                   "Tags can be read through AVFoundation, but embedded-tag writes are currently supported only for MP3.")
    }

    private func embeddedTags(_ call: AutomationCall) async throws -> AutomationEmbeddedTagsResult {
        let tracks = try await tagTargets(call), access = AutomationFileAccess(call.session)
        var results: [AutomationEmbeddedTagTrack] = []
        for track in tracks { results.append(await Self.readTags(track, access)) }
        return AutomationEmbeddedTagsResult(
            dryRun: false, applied: false, libraryRevision: try await call.session.read { try Queries.libraryRevision($0) }, tracks: results,
            message: "Tags were read from the active audio files; App metadata was not changed.")
    }

    private func patchEmbeddedTags(_ call: AutomationCall) async throws -> AutomationEmbeddedTagsResult {
        let parameters = call.parameters, tracks = try await tagTargets(call)
        guard let raw = try parameters.object("fields"), (1...16).contains(raw.count) else { throw AutomationParameterError.missing("fields") }
        var fields: [String: String?] = [:]
        for (name, value) in raw {
            guard MP3EmbeddedTagService.supportedFields.contains(name) else { throw AutomationParameterError.invalidValue("fields.\(name)") }
            switch value {
            case .string(let text) where text.count <= 16_384: fields.updateValue(text, forKey: name)
            case .null: fields.updateValue(nil, forKey: name)
            default: throw AutomationParameterError.invalidValue("fields.\(name)")
            }
        }
        let expected = try Queries.revisions(parameters.object("expectedRevisions"))
        guard tracks.allSatisfy({ expected[Queries.uuid($0.id)] != nil }) else { throw AutomationParameterError.missing("expectedRevisions for every Track") }

        let access = AutomationFileAccess(call.session)
        let (previews, requests) = try await offMain { [fields] in
            var previews: [AutomationEmbeddedTagTrack] = [], requests: [MP3EmbeddedTagService.WriteRequest] = []
            for track in tracks {
                let id = Queries.uuid(track.id), revision = AutomationRevision.token(track.revision)
                guard expected[id] == revision else {
                    previews.append(Self.tag(track, nil, "conflict", "Track metadata changed after the write was reviewed."))
                    continue
                }
                guard let url = try? access.audioFile(of: track) else {
                    previews.append(Self.tag(track, nil, "unsupported", "The active audio file is unavailable or not authorized."))
                    continue
                }
                guard url.pathExtension.lowercased() == "mp3" else {
                    previews.append(Self.tag(track, url, "unsupported", "Only MP3 files with safely editable ID3v2 tags can be written."))
                    continue
                }
                do {
                    previews.append(Self.tag(track, url, isWritable: true, values: Self.values(try MP3EmbeddedTagService.read(from: url)), "ready"))
                    requests.append(.init(trackID: id, fileURL: url, fileName: url.lastPathComponent, expectedTrackRevision: revision, fields: fields))
                } catch {
                    previews.append(Self.tag(track, url, "unsupported", MP3EmbeddedTagService.publicMessage(for: error)))
                }
            }
            return (previews, requests)
        }
        let dryRun = try call.dryRun(), revision = try await call.session.read { try Queries.libraryRevision($0) }
        func result(_ message: String, job: LibraryOperationTaskDescriptor? = nil) -> AutomationEmbeddedTagsResult {
            AutomationEmbeddedTagsResult(dryRun: dryRun, applied: false, libraryRevision: revision, tracks: previews, job: job.map(AutomationJobProjection.makeJobSummary), message: message)
        }
        guard !requests.isEmpty else { return result("No eligible MP3 files were found; no files were changed.") }
        guard !dryRun else { return result("Preview only. The listed ID3 fields are ready for an atomic MP3 update.") }
        try await call.confirmed(
            details: .object(["trackCount": .number(Double(requests.count)), "fields": .array(fields.keys.sorted().map(AutomationJSONValue.string)),
                              "requiresForegroundConfirmation": .boolean(true)]),
            title: "写入 \(requests.count) 个 MP3 文件标签？", text: "将按预览写入 ID3 标签并替换原音频文件；每首歌曲分别校验，失败的文件保持原样。")
        guard let job = call.session.startEmbeddedTagJob(requests) else { throw AutomationFailure.jobNotAccepted }
        return result("The embedded-tag Job was started. Query jobs.get for per-file completion and failures.", job: job)
    }

    // MARK: Documents

    private func export(_ call: AutomationCall) async throws -> AutomationMetadataDocument {
        let parameters = call.parameters, libraryID = call.libraryID
        let ids = try parameters.uuidArray("trackIDs", maximumCount: 100)
        let limit = try parameters.integer("limit", default: 100), offset = try parameters.integer("offset", default: 0)
        let revision = try await call.session.read { try Queries.libraryRevision($0) }
        guard ids.isEmpty else {
            guard Set(ids).count == ids.count, parameters.values["offset"] == nil, parameters.values["limit"] == nil else {
                throw AutomationParameterError.invalidValue("trackIDs/limit/offset")
            }
            let tracks = try await call.records(ids)
            return AutomationMetadataDocument(sourceLibraryID: libraryID, revision: revision, offset: 0, limit: tracks.count, total: tracks.count, nextOffset: nil,
                                              tracks: tracks.map(Queries.document))
        }
        guard (1...100).contains(limit), offset >= 0 else { throw AutomationParameterError.outOfRange("limit/offset") }
        return try await call.session.read { store in
            let all = try store.trackIDs(matching: .all([]), orderedBy: [TrackOrdering(.addedAt)]).value
            let page = try store.trackRecords(Array(all.dropFirst(offset).prefix(limit))).value, end = offset + page.count
            return AutomationMetadataDocument(sourceLibraryID: libraryID, revision: revision, offset: offset, limit: limit, total: all.count,
                                              nextOffset: end < all.count ? end : nil, tracks: page.map(Queries.document))
        }
    }

    private func importDocument(_ call: AutomationCall) async throws -> AutomationMetadataImportResult {
        let parameters = call.parameters, session = call.session
        guard let raw = parameters.values["document"] else { throw AutomationParameterError.missing("document") }
        let document: AutomationMetadataDocument
        do {
            document = try AutomationWireCoding.decoder().decode(AutomationMetadataDocument.self, from: AutomationWireCoding.encoder().encode(raw))
        } catch {
            throw AutomationParameterError.invalidValue("document")
        }
        let sourceIDs = Set(document.tracks.map(\.id))
        guard document.schemaVersion == 1, (1...100).contains(document.tracks.count), sourceIDs.count == document.tracks.count else {
            throw AutomationParameterError.invalidValue("document")
        }
        let overwrites = try parameters.boolean("overwriteExistingFields", default: false), dryRun = try call.dryRun()
        let revision = try await session.read { try Queries.libraryRevision($0) }
        try call.expect(try parameters.string("expectedRevision"), is: revision, message: "The library changed since it was queried.")

        let rawMap = try parameters.object("trackIDMap") ?? [:], isOwn = document.sourceLibraryID == call.libraryID
        guard rawMap.count <= 500 else { throw AutomationParameterError.outOfRange("trackIDMap") }
        var map: [UUID: UUID] = [:]
        for (key, value) in rawMap {
            guard let from = UUID(uuidString: key), sourceIDs.contains(from), case .string(let text) = value, let to = UUID(uuidString: text) else {
                throw AutomationParameterError.invalidValue("trackIDMap")
            }
            map[from] = to
        }
        guard isOwn || Set(map.keys) == sourceIDs else { throw AutomationParameterError.invalidValue("trackIDMap.crossLibraryRequired") }
        let targets = document.tracks.map { map[$0.id] ?? $0.id }
        guard Set(targets).count == targets.count else { throw AutomationParameterError.invalidValue("trackIDMap.duplicateTargets") }

        let known = Dictionary(uniqueKeysWithValues: try await session.read { try $0.trackRecords(targets.map(\.uuidString)).value }.map { ($0.id, $0) })
        var items: [AutomationMetadataImportItem] = [], ready: [Int: (track: TrackRecord, patch: Patch)] = [:]
        for (record, target) in zip(document.tracks, targets) {
            let wanted = try Patch(.track, record.fields)
            func add(_ status: String, fields: [String] = [], _ message: String) {
                items.append(AutomationMetadataImportItem(sourceTrackID: record.id, targetTrackID: target, status: status, fields: fields, message: message))
            }
            guard let track = known[target.uuidString] else { add("missing", "No active-library Track matches this document entry."); continue }
            guard !isOwn || record.revision == AutomationRevision.token(track.revision) else {
                add("conflict", "The Track metadata changed after this document was exported.")
                continue
            }
            let current = Patch.current(track)
            let patch = (overwrites ? wanted : wanted.filling(current, userFields: track.userFields)).changing(current)
            guard !patch.isEmpty else { add("unchanged", "No eligible metadata fields would change."); continue }
            ready[items.count] = (track, patch)
            add("ready", fields: patch.fields, "Metadata fields are ready to apply.")
        }
        func result(applied: Bool = false, revision: String, _ message: String) -> AutomationMetadataImportResult {
            AutomationMetadataImportResult(libraryID: call.libraryID, sourceLibraryID: document.sourceLibraryID, dryRun: dryRun, applied: applied, items: items,
                                           revision: revision, message: message)
        }
        if dryRun { return result(revision: revision, "Preview only; no metadata was written.") }
        if items.contains(where: { $0.status == "missing" }) {
            return result(revision: revision, "No metadata was written because one or more target Tracks are missing.")
        }
        guard !ready.isEmpty else { return result(revision: revision, "No eligible metadata fields required an update.") }
        try await call.confirmed(
            details: .object(["trackCount": .number(Double(ready.count)), "sourceLibraryID": .string(document.sourceLibraryID.uuidString),
                              "expectedRevision": .string(revision), "requiresForegroundConfirmation": .boolean(true)]),
            title: "导入曲目元数据？", text: overwrites ? "要用文档里的信息改写 \(ready.count) 首歌曲吗？" : "要为 \(ready.count) 首歌曲补充空缺的信息吗？")

        for (index, entry) in ready.sorted(by: { $0.key < $1.key }) {
            let item = items[index]
            var status = "updated", message = "Metadata was written through the App-owned persistence path."
            do {
                if try await !session.applyTrackEdit(entry.patch.trackEdit, to: [entry.track]).conflicted.isEmpty {
                    (status, message) = ("conflict", "The Track changed after preview; no metadata was written.")
                }
            } catch {
                Log.error("[AutomationMetadata] \(entry.track.id) not imported: \(error)", category: .library)
                (status, message) = ("failed", "The App could not persist this Track's metadata.")
            }
            items[index] = AutomationMetadataImportItem(sourceTrackID: item.sourceTrackID, targetTrackID: item.targetTrackID, status: status, fields: item.fields, message: message)
        }
        let hasFailure = items.contains { ["failed", "conflict"].contains($0.status) }
        return result(applied: items.contains { $0.status == "updated" }, revision: try await session.read { try Queries.libraryRevision($0) },
                      hasFailure ? "Metadata import finished with conflicts or item failures; inspect each item status."
                          : "Track metadata import completed through the App-owned persistence path.")
    }

    // MARK: Lookup

    private nonisolated static func duration(_ track: TrackRecord) -> Double { Double(track.durationMs) / 1000 }

    private func searchQQ(_ track: TrackRecord) async throws -> [QQMusicArtworkCandidate] {
        try await QQMusicHelperProcess.shared.searchTrackArtwork(title: track.title, artist: track.artist, album: track.album,
                                                                 duration: Int(Self.duration(track).rounded()), limit: 5)
    }

    private func searchMusicBrainz(_ track: TrackRecord) async throws -> [MusicBrainzAutomationCandidate] {
        try await MusicBrainzAutomationProvider.shared.search(title: track.title, artist: track.artist, album: track.album, durationSeconds: Self.duration(track))
    }

    private func search(_ call: AutomationCall) async throws -> AutomationMetadataSearchResult {
        let id = try call.parameters.uuid("trackID", required: true)!, track = try await call.record(id)
        func quality(_ title: String?, _ artist: String?, _ album: String?, _ seconds: Int?) -> Double? {
            AutomationMetadataQualityEvaluator.score(
                queryTitle: track.title, queryArtist: track.artist, queryAlbum: track.album, queryDurationSeconds: Self.duration(track),
                candidateTitle: title, candidateArtist: artist, candidateAlbum: album, candidateDurationSeconds: seconds.map(Double.init))
        }
        var warnings: [String: String] = [:], candidates: [AutomationMetadataCandidate] = []
        do {
            candidates += try await searchQQ(track).map { found in
                let artist = found.artist ?? found.artistName
                return AutomationMetadataCandidate(
                    candidateID: found.songMid, provider: found.source, title: found.title, artist: artist, album: found.album, durationSeconds: found.duration,
                    confidence: found.confidence, matchQuality: quality(found.title, artist, found.album, found.duration), imageURL: found.imageURL)
            }
        } catch {
            warnings["QQMusic"] = error.localizedDescription
        }
        do {
            candidates += try await searchMusicBrainz(track).map { found in
                AutomationMetadataCandidate(
                    candidateID: "musicbrainz:\(found.recordingID)", provider: "MusicBrainz", title: found.title, artist: found.artist, album: found.album,
                    durationSeconds: found.durationSeconds, confidence: nil, matchQuality: quality(found.title, found.artist, found.album, found.durationSeconds), imageURL: nil)
            }
        } catch {
            warnings["MusicBrainz"] = error.localizedDescription
        }
        candidates.sort {
            let (left, right) = ($0.matchQuality ?? -1, $1.matchQuality ?? -1)
            if left != right { return left > right }
            return $0.provider != $1.provider ? $0.provider < $1.provider : ($0.candidateID ?? "") < ($1.candidateID ?? "")
        }
        let message = switch (candidates.isEmpty, warnings.isEmpty) {
        case (true, true): "Metadata providers returned no candidates."
        case (true, false): "No provider returned candidates; inspect providerWarnings for failures."
        case (false, true): "Candidates were ranked with provider-neutral field matching; no metadata was changed."
        case (false, false): "Candidates are available from some providers; inspect providerWarnings for incomplete results."
        }
        return AutomationMetadataSearchResult(
            trackID: id, queryTitle: track.title, queryArtist: track.artist, queryAlbum: track.album, candidates: candidates,
            revision: AutomationRevision.token(track.revision), message: message, providerWarnings: warnings.isEmpty ? nil : warnings)
    }

    /// A chosen candidate's details, as patch values.
    private func details(_ candidateID: String, for track: TrackRecord) async throws -> [String: AutomationJSONValue] {
        func reach<Value>(_ provider: String, _ body: () async throws -> Value) async throws -> Value {
            do { return try await body() } catch {
                throw AutomationFailure(.serverUnavailable, "The \(provider) metadata provider could not complete the request.", retryable: true,
                                        details: .object(["reason": .string(error.localizedDescription)]))
            }
        }
        var values: [String: AutomationJSONValue] = [:]
        func put(_ key: String, _ text: String?) {
            if let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { values[key] = .string(text) }
        }
        func putTags(_ tags: [String]) { if !tags.isEmpty { values["genreTags"] = .array(tags.map(AutomationJSONValue.string)) } }
        if candidateID.hasPrefix("musicbrainz:") {
            let id = String(candidateID.dropFirst("musicbrainz:".count))
            guard try await reach("MusicBrainz", { try await searchMusicBrainz(track) }).contains(where: { $0.recordingID == id }) else {
                throw AutomationParameterError.missingResource("candidateID")
            }
            guard let detail = try await reach("MusicBrainz", { try await MusicBrainzAutomationProvider.shared.recording(id: id) }) else {
                throw AutomationParameterError.missingResource("metadata candidate detail")
            }
            put("title", detail.title); put("artist", detail.artist); put("album", detail.album)
            putTags(detail.genreTags)
            // A year and month alone count from their first day.
            put("releaseDate", detail.releaseDate.flatMap { TrackEditValues.releaseDate($0.count == 7 ? $0 + "-01" : $0) })
            put("musicBrainzReleaseID", detail.releaseID)
            put("metadataSource", MetadataDetailSource.musicbrainz.rawValue)
            put("metadataFetchedAt", Date().formatted(.iso8601))
        } else {
            guard try await reach("QQMusic", { try await searchQQ(track) }).contains(where: { $0.songMid == candidateID }) else {
                throw AutomationParameterError.missingResource("candidateID")
            }
            let detail = try await reach("QQMusic") {
                try await MetadataDetailCoordinator.shared.fetchTrackDetail(title: track.title, artist: track.artist, album: track.album, songMid: candidateID,
                                                                            duration: Int(Self.duration(track).rounded()))
            }
            put("title", detail.title); put("artist", detail.artist); put("album", detail.album); put("description", detail.description)
            putTags(detail.genreTags)
            put("language", detail.language); put("labelOrCompany", detail.labelOrCompany); put("releaseDate", detail.releaseDate.map(TrackEditValues.day))
            put("qqMusicSongMid", detail.qqMusicSongMid)
            put("metadataSource", detail.source.rawValue)
            put("metadataFetchedAt", (detail.fetchedAt ?? Date()).formatted(.iso8601))
            if (0...1).contains(detail.confidence) { values["metadataConfidence"] = .number(detail.confidence) }
        }
        return values
    }

    private func applyCandidate(_ call: AutomationCall) async throws -> AutomationMetadataCandidateApplyResult {
        let parameters = call.parameters
        let id = try parameters.uuid("trackID", required: true)!
        let candidateID = try parameters.string("candidateID", required: true)!.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidateID.isEmpty else { throw AutomationParameterError.missingResource("trackID/candidateID") }
        let dryRun = try call.dryRun(), overwrites = try parameters.boolean("overwriteExistingFields", default: false)
        let expected = try parameters.string("expectedRevision"), seen = try await call.record(id)
        func result(_ outcome: AutomationWriteOutcome, _ values: [String: AutomationJSONValue] = [:], _ message: String) -> AutomationMetadataCandidateApplyResult {
            AutomationMetadataCandidateApplyResult(
                trackID: id, candidateID: candidateID, dryRun: dryRun, overwriteExistingFields: overwrites, previewPatch: values,
                mutation: AutomationMetadataMutationResult(applied: !dryRun && !outcome.updated.isEmpty, dryRun: dryRun, updatedTrackIDs: outcome.updated,
                                                           skippedTrackIDs: outcome.skipped, conflictedTrackIDs: outcome.conflicted, message: message))
        }
        if let expected, expected != AutomationRevision.token(seen.revision) {
            return result(.init(conflicted: [id]), [:], "The Track changed after the candidate was selected. Search again before applying.")
        }
        let found = try await details(candidateID, for: seen)
        let current = Patch.current(seen), wanted = try Patch(.track, found)
        let isLookup: (String) -> Bool = { ["qqMusicSongMid", "metadataSource", "metadataFetchedAt", "metadataConfidence"].contains($0) }
        let filled = Set(wanted.filling(current, userFields: seen.userFields).fields)
        // Where the values came from is always recorded, unless the user wrote it.
        let values = found.filter { key, _ in overwrites || filled.contains(key) || (isLookup(key) && !seen.userFields.contains(key)) }
        let patch = try Patch(.track, values).changing(current)
        guard !patch.isEmpty else { return result(.init(skipped: [id]), values, "The Track already has these values.") }
        if dryRun { return result(.init(), values, "Preview only. Existing values are preserved unless overwriteExistingFields is true.") }
        let outcome = try await call.session.applyTrackEdit(patch.trackEdit, to: [seen])
        return result(outcome, values, outcome.conflicted.isEmpty ? "The selected metadata candidate was applied through the App-owned metadata persistence path."
            : "The Track changed while the candidate was fetched; nothing was written.")
    }

    // MARK: Writing

    private func patch(_ call: AutomationCall) async throws -> AutomationMetadataMutationResult {
        let parameters = call.parameters
        guard let values = try parameters.object("patch"), !values.isEmpty else { throw AutomationParameterError.missing("patch") }
        let ids = try parameters.uuidArray("trackIDs"), single = try parameters.uuid("trackID"), entity = try await call.entity(tracks: false)
        guard [!ids.isEmpty, single != nil, entity != nil].count(where: { $0 }) == 1 else { throw AutomationParameterError.invalidValue("metadata target") }
        guard let entity else {
            if single != nil, try parameters.object("expectedRevisions") != nil { throw AutomationParameterError.invalidValue("expectedRevisions") }
            var revisions = try Queries.revisions(parameters.object("expectedRevisions"))
            if let single { revisions[single] = try parameters.string("expectedRevision") }
            return try await patchTracks(call, single.map { [$0] } ?? ids, try Patch(.track, values), revisions)
        }
        let dryRun = try call.dryRun(), expected = try parameters.string("expectedRevision")
        let patch: Patch, what: String
        switch entity {
        case .track: throw AutomationParameterError.invalidValue("metadata target")
        case .artist(let artist): (patch, what) = (try Patch(.artist, values).changing(.current(artist)), "Artist")
        case .album(let album): (patch, what) = (try Patch(.album, values).changing(.current(album)), "Album")
        case .playlist(let playlist):
            let wanted = try Patch(.playlist, values)
            if let name = wanted.text("name"), name.count > 255 { throw AutomationParameterError.outOfRange("patch.name") }
            (patch, what) = (wanted.changing(.current(playlist)), "Playlist")
        }
        let outcome = try await write(patch, to: entity, expected, dryRun, call.session)
        func only(_ kind: LibraryRevision.Kind, _ ids: [UUID]) -> [UUID] { entity.kind == kind ? ids : [] }
        return AutomationMetadataMutationResult(
            applied: !dryRun && !outcome.updated.isEmpty, dryRun: dryRun,
            updatedArtistIDs: only(.artist, outcome.updated), skippedArtistIDs: only(.artist, outcome.skipped), conflictedArtistIDs: only(.artist, outcome.conflicted),
            updatedAlbumIDs: only(.album, outcome.updated), skippedAlbumIDs: only(.album, outcome.skipped), conflictedAlbumIDs: only(.album, outcome.conflicted),
            updatedPlaylistIDs: only(.playlist, outcome.updated), skippedPlaylistIDs: only(.playlist, outcome.skipped),
            conflictedPlaylistIDs: only(.playlist, outcome.conflicted), message: Self.message(what, outcome, dryRun))
    }

    /// One edit of one entity, if it is still as the client saw it.
    private func write(_ patch: Patch, to entity: AutomationEntity, _ expected: String?, _ dryRun: Bool, _ session: StoreLibrarySession) async throws -> AutomationWriteOutcome {
        let id = entity.id, key = entity.key, revision = entity.revision, kind = entity.kind
        if let expected, expected != entity.token { return .init(conflicted: [id]) }
        guard !patch.isEmpty else { return .init(skipped: [id]) }
        guard !dryRun else { return .init(updated: [id]) }
        do {
            try await session.write { store in
                _ = try await store.expecting([revision]) {
                    let (name, edit) = patch.entityEdit
                    switch kind {
                    case .artist: _ = try await store.applyArtistEdit(key, name: name, edit)
                    case .album: _ = try await store.applyAlbumEdit(key, title: name, edit)
                    default: _ = try await store.updatePlaylist(key, name: patch.text("name"), description: patch.values["description"].map { _ in patch.text("description") ?? "" })
                    }
                }
            }
            return .init(updated: [id])
        } catch CommandError.changed {
            return .init(conflicted: [id])
        }
    }

    private static func message(_ what: String, _ outcome: AutomationWriteOutcome, _ dryRun: Bool) -> String {
        if !outcome.conflicted.isEmpty { return "The \(what) changed after it was queried; nothing was written." }
        if dryRun { return "Preview only. \(what) metadata belongs to the Library." }
        return outcome.updated.isEmpty ? "\(what) metadata already matches the requested values." : "\(what) metadata updated."
    }

    private func patchTracks(_ call: AutomationCall, _ ids: [UUID], _ patch: Patch, _ revisions: [UUID: String]) async throws -> AutomationMetadataMutationResult {
        let tracks = try await call.records(ids)
        let changing = try await offMain { tracks.filter { !patch.changing(.current($0)).isEmpty } }
        let conflicted = Set(tracks.filter { track in revisions[Queries.uuid(track.id)].map { $0 != AutomationRevision.token(track.revision) } ?? false }.map(\.id))
        let targets = changing.filter { !conflicted.contains($0.id) }, isChanging = Set(changing.map(\.id))
        let skipped = tracks.filter { !isChanging.contains($0.id) && !conflicted.contains($0.id) }.map { Queries.uuid($0.id) }
        if try call.dryRun() {
            return AutomationMetadataMutationResult(
                applied: false, dryRun: true, updatedTrackIDs: targets.map { Queries.uuid($0.id) }, skippedTrackIDs: skipped, conflictedTrackIDs: conflicted.map(Queries.uuid),
                message: "Preview only. This updates App-owned metadata and never writes embedded file tags.")
        }
        if ids.count >= 10 {
            guard try call.parameters.boolean("confirm", default: false) else {
                throw AutomationFailure.confirmationRequired("批量修改歌曲信息需要 confirm=true，并由播放器在前台确认。", details: .object([
                    "operation": .string(AutomationMethod.metadataPatch), "trackCount": .number(Double(ids.count)), "threshold": .number(10),
                    "requiresForegroundConfirmation": .boolean(true),
                ]))
            }
            if !AutomationBatchExecutionContext.aggregateConfirmationApproved {
                try await call.confirmed(title: "修改 \(ids.count) 首歌曲的信息？", text: "修改会写入资料库，音频文件和其中的标签保持原样。")
            }
        }
        let outcome = try await call.session.applyTrackEdit(patch.trackEdit, to: targets, revisions: revisions)
        let conflicts = conflicted.map(Queries.uuid) + outcome.conflicted
        // A conflicted song was not written; saying so keeps callers from
        // trusting a stale revision.
        return AutomationMetadataMutationResult(
            applied: !outcome.updated.isEmpty, dryRun: false, updatedTrackIDs: outcome.updated, skippedTrackIDs: skipped, conflictedTrackIDs: conflicts,
            message: conflicts.isEmpty ? "App metadata updated; original file tags were not changed." : "Some Tracks changed after the query and were left untouched.")
    }

    // MARK: Retained values

    /// Lets go of what an upgraded library shows only because the old one
    /// did. The user's own values are kept.
    private func releaseRetained(_ call: AutomationCall) async throws -> AutomationMetadataReleaseResult {
        let parameters = call.parameters, session = call.session
        var ids = try parameters.uuidArray("trackIDs")
        if let id = try parameters.uuid("trackID") { ids.append(id) }
        let entity = try await call.entity(tracks: false), isLibrary = try parameters.boolean("library", default: false)
        guard [!ids.isEmpty, entity != nil, isLibrary].count(where: { $0 }) == 1 else {
            throw AutomationParameterError.missing("exactly one of trackIDs, artistID, albumKey or library:true")
        }
        let scope: LegacyScope
        switch entity {
        case .artist(let artist)?: scope = .artists([artist.id])
        case .album(let album)?: scope = .albums([album.id])
        case .track?, .playlist?: throw AutomationParameterError.invalidValue("playlistID")
        case nil: scope = isLibrary ? .library : .tracks(try await call.records(ids).map(\.id))
        }
        let (count, total) = try await session.read { (try $0.legacyValueCount(scope), try $0.legacyValueCount()) }
        guard try !call.dryRun() else {
            return AutomationMetadataReleaseResult(applied: false, dryRun: true, releasedCount: count, remainingCount: total,
                                                   message: "Preview only. These fields would show the file's tags or a provider's value.")
        }
        if count > 0, isLibrary || ids.count >= 10 {
            try await call.confirmed(title: "改用文件标签与联网信息？", text: "\(count) 项从旧资料库沿用的信息会换成文件标签或联网查到的内容，亲自修改过的保持原样。")
        }
        guard let store = session.store else { throw StoreLibrarySessionError.closed }
        let changed = try await store.releaseLegacyValues(scope) != nil
        let left = try await session.read { try $0.legacyValueCount() }
        return AutomationMetadataReleaseResult(applied: changed, dryRun: false, releasedCount: total - left, remainingCount: left,
                                               message: changed ? "Retained values were released." : "Nothing here is retained from an old Library.")
    }
}
