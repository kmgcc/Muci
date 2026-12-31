import Foundation
import MuciLibraryStore
import MuciLyrics
import MuciMetadata
import MuciModels
import MuciPlayer
import PlayerAutomationProtocol

/// A song's lyrics: reading them, finding better ones, and writing the
/// listener's choice.
@MainActor
final class AutomationLyricsHandler {
    private let sessionAccess: AutomationSessionAccess

    init(appSession: AppSessionHost?) {
        sessionAccess = AutomationSessionAccess(appSession: appSession)
    }

    func handle(_ request: AutomationRequest) async -> AutomationResponse {
        await sessionAccess.respond(request) { call in
            switch request.method {
            case AutomationMethod.lyricsGet: try await self.get(call)
            case AutomationMethod.lyricsSearch, AutomationMethod.lyricsCandidates: try await self.search(call)
            case AutomationMethod.lyricsCompare: try await self.compare(call)
            case AutomationMethod.lyricsApply: try await self.apply(call)
            case AutomationMethod.lyricsClean: try await self.clean(call)
            case AutomationMethod.lyricsRefresh: try await self.refresh(call)
            default: throw AutomationFailure(.methodNotFound, "Unsupported automation method: \(request.method).")
            }
        }
    }

    private func track(_ call: AutomationCall) async throws -> TrackRecord {
        try await call.record(try call.parameters.uuid("trackID", required: true)!)
    }

    private func get(_ call: AutomationCall) async throws -> AutomationLyricsDetail {
        let track = try await track(call), lyrics = try await call.session.read { try $0.lyrics(track.id) }
        func text(_ format: LyricsFormat) -> String? { lyrics.first { $0.format == format }?.text }
        return AutomationLyricsDetail(trackID: AutomationLibraryQueries.uuid(track.id), status: AutomationLibraryQueries.status(track.lyrics), ttml: text(.ttml),
                                      plainText: text(.lrc) ?? text(.text))
    }

    // MARK: Candidates

    private struct Search: Equatable {
        var track: String
        var mode: LDDCMode
        var translation: Bool
        var sources: Set<LDDCSource>
    }

    /// The last search of each song, for `lyrics.candidates`.
    private var searches: [UUID: (search: Search, result: LyricsSearchHelper.SearchResult)] = [:]

    private func search(_ call: AutomationCall) async throws -> AutomationLyricsSearchResult {
        let parameters = call.parameters, track = try await track(call), id = AutomationLibraryQueries.uuid(track.id)
        guard let mode = LDDCMode(rawValue: try parameters.string("mode") ?? LDDCMode.verbatim.rawValue) else { throw AutomationParameterError.invalidValue("mode") }
        var sources = LyricsSearchHelper.defaultLDDCSources.union([.AMLLDB])
        if let value = parameters.values["sources"] {
            guard case .array(let names) = value, !names.isEmpty, names.count <= LDDCSource.allCases.count else { throw AutomationParameterError.invalidValue("sources") }
            sources = Set(try names.map { name in
                guard case .string(let name) = name, let source = LDDCSource(rawValue: name) else { throw AutomationParameterError.invalidValue("sources") }
                return source
            })
        }
        let query = Search(track: track.id, mode: mode, translation: try parameters.boolean("translation", default: true), sources: sources)
        let looksAgain = try parameters.boolean("refresh", default: false) || call.request.method == AutomationMethod.lyricsSearch
        let cached = looksAgain ? nil : searches[id].flatMap { $0.search == query ? $0.result : nil }
        let result: LyricsSearchHelper.SearchResult
        if let cached {
            result = cached
        } else {
            result = await LyricsSearchHelper.performFullSearch(
                title: track.title, artist: track.artist.isEmpty ? nil : track.artist, album: track.album.isEmpty ? nil : track.album,
                duration: track.durationMs > 0 ? Double(track.durationMs) / 1000 : nil, lddcSources: sources.subtracting([.AMLLDB]),
                enableAMLLDB: sources.contains(.AMLLDB), mode: mode, translation: query.translation,
                searchCoordinator: try call.playback.cacheServices.lyricsSearchCoordinator)
            if searches.count >= 256, searches[id] == nil, let any = searches.keys.first { searches[any] = nil }
            searches[id] = (query, result)
        }
        let message = if cached != nil { "Returned the last cached provider search for this Track." } else if result.candidates.isEmpty {
            "No lyrics candidates were returned by the configured providers."
        } else {
            "Lyrics candidates were searched and ranked by the existing App provider pipeline."
        }
        return AutomationLyricsSearchResult(
            trackID: id, queryTitle: result.queryTitle, queryArtist: result.queryArtist, queryAlbum: result.queryAlbum, mode: mode.rawValue,
            candidates: result.candidates.map { found in
                AutomationLyricsCandidate(source: found.source, songID: found.songId, score: found.score, normalizedScore: found.normalizedScore(), title: found.title,
                                          artist: found.artist, album: found.album, durationMs: found.durationMs, mode: mode.rawValue, extra: found.extra)
            },
            amlldbCount: result.amlldbCount, lddcCount: result.lddcCount, message: message)
    }

    private static func candidate(_ values: [String: AutomationJSONValue]) throws -> (wire: AutomationLyricsCandidate, mode: LDDCMode) {
        func text(_ key: String) -> String? { if case .string(let text)? = values[key] { text } else { nil } }
        func number(_ key: String) throws -> Double? {
            guard let value = values[key], value != .null else { return nil }
            guard case .number(let number) = value, number.isFinite else { throw AutomationParameterError.invalidType("candidate.\(key)", expected: "number") }
            return number
        }
        guard let source = text("source"), !source.isEmpty, let songID = text("songID"), !songID.isEmpty, let title = text("title"), !title.isEmpty,
              let mode = text("mode").flatMap(LDDCMode.init(rawValue:)) else { throw AutomationParameterError.invalidValue("candidate") }
        let score = try number("score") ?? 0
        var extra: [String: String]?
        if case .object(let raw)? = values["extra"] { extra = raw.compactMapValues { if case .string(let text) = $0 { text } else { nil } } }
        let duration = try number("durationMs").map { value -> Int in
            guard let whole = Int(exactly: value) else { throw AutomationParameterError.invalidType("candidate.durationMs", expected: "integer") }
            return whole
        }
        return (AutomationLyricsCandidate(
            source: source, songID: songID, score: score, normalizedScore: try number("normalizedScore") ?? (source == "AMLLDB" ? score * 100 : score), title: title,
            artist: text("artist"), album: text("album"), durationMs: duration, mode: mode.rawValue, extra: extra), mode)
    }

    private static func quality(_ mode: LDDCMode) -> Int { mode == .verbatim ? 2 : 1 }

    private func compare(_ call: AutomationCall) async throws -> AutomationLyricsComparisonResult {
        let track = try await track(call)
        guard let values = try call.parameters.object("candidate") else { throw AutomationParameterError.missing("candidate") }
        let (candidate, mode) = try Self.candidate(values)
        let current = LyricsKindOrder.quality(track.lyrics), offered = Self.quality(mode)
        return AutomationLyricsComparisonResult(
            trackID: AutomationLibraryQueries.uuid(track.id), currentStatus: AutomationLibraryQueries.status(track.lyrics), currentQuality: current, candidate: candidate,
            candidateQuality: offered, shouldReplace: offered > current,
            message: offered > current ? "The candidate is a higher synchronization quality than the current lyrics."
                : "The current lyrics are equal or higher quality; no replacement is recommended.")
    }

    // MARK: Writing

    private func apply(_ call: AutomationCall) async throws -> AutomationLyricsApplyResult {
        let parameters = call.parameters, track = try await track(call), id = AutomationLibraryQueries.uuid(track.id)
        let values = try parameters.object("candidate"), text = try parameters.string("ttmlText")?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (values != nil) != (text?.isEmpty == false) else { throw AutomationParameterError.invalidValue("candidate/ttmlText") }
        let force = try parameters.boolean("force", default: false), dryRun = try call.dryRun(), cleans = try parameters.boolean("cleanMetadata", default: true)
        let translation = try parameters.boolean("translation", default: true), expected = try parameters.string("expectedRevision")
        let chosen = try values.map(Self.candidate)
        func cleaned(_ ttml: String) async throws -> String {
            guard cleans else { return ttml }
            return try await offMain { LyricsFormatSupport.sanitizeTTML(ttml, trackTitle: track.title, artist: track.artist).sanitized }
        }
        var ttml: String?
        if chosen == nil, let text {
            // What the lyrics view can show is what may be stored.
            guard let valid = try await offMain({ LyricsFormatSupport.validateTTML(text).isValid ? LyricsFormatSupport.normalizedTTMLText(text) : nil }) else {
                throw AutomationParameterError.invalidValue("ttmlText")
            }
            ttml = try await cleaned(valid)
        }
        try call.expect(expected, is: AutomationRevision.token(track.revision), message: "Track metadata changed after the lyrics query.")
        func result(_ outcome: LibraryAutomationLyricsApplyOutcome) -> AutomationLyricsApplyResult {
            AutomationLyricsApplyResult(
                trackID: id, applied: outcome.applied, dryRun: dryRun, force: force, input: chosen == nil ? "ttmlText" : "candidate", candidate: chosen?.wire,
                ttmlByteCount: chosen == nil ? ttml?.utf8.count : nil, currentQuality: outcome.currentQuality, candidateQuality: outcome.candidateQuality,
                message: outcome.message)
        }
        if dryRun {
            let quality = chosen.map { Self.quality($0.mode) } ?? ttml.map(StoreLibrarySession.lyricsQuality) ?? 0
            let message = if chosen == nil { "Preview only. The supplied TTML text will replace the current lyrics directly." } else if force {
                "Preview only. The selected candidate will replace the current lyrics."
            } else {
                "Preview only. The candidate will replace the current lyrics only when its fetched quality is higher."
            }
            return result(.init(applied: false, conflicted: false, currentQuality: LyricsKindOrder.quality(track.lyrics), candidateQuality: quality, message: message))
        }
        if let chosen {
            guard LDDCSource(rawValue: chosen.wire.source) != nil else { throw AutomationParameterError.invalidValue("candidate.source") }
            let wire = chosen.wire
            let candidate = LDDCCandidate(source: wire.source, songId: wire.songID, score: wire.score, title: wire.title, artist: wire.artist, album: wire.album,
                                          durationMs: wire.durationMs, extra: wire.extra)
            guard let found = await LyricsSearchHelper.fetchTTMLForAutomation(candidate: candidate, mode: chosen.mode, translation: translation,
                                                                             amllDBService: try call.playback.cacheServices.amllDBService) else {
                throw AutomationFailure(.internalError, "The selected lyrics candidate could not be fetched or converted.", retryable: true,
                                        details: .object(["trackID": .string(id.uuidString), "candidateID": .string(wire.id)]))
            }
            ttml = try await cleaned(found)
        }
        // Lyrics the client wrote itself always win; a provider's must be better.
        let outcome = await call.session.applyLyrics(ttml ?? "", to: id, force: force || chosen == nil, expectedRevision: expected)
        if outcome.conflicted {
            let now = try await call.record(id)
            throw AutomationFailure.conflict(expected: expected ?? AutomationRevision.token(track.revision), actual: AutomationRevision.token(now.revision), message: outcome.message)
        }
        return result(outcome)
    }

    private func clean(_ call: AutomationCall) async throws -> AutomationLyricsCleanResult {
        let track = try await track(call), id = AutomationLibraryQueries.uuid(track.id), dryRun = try call.dryRun()
        let stored = try await call.session.read { try $0.lyrics(track.id) }
        let cleaned = try await offMain { () -> (sanitized: String, removedCount: Int)? in
            let text = stored.first { $0.format == .ttml }?.text ?? stored.lazy.compactMap { LyricsFormatSupport.normalizedTTMLText($0.text) }.first
            guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return LyricsFormatSupport.sanitizeTTML(text, trackTitle: track.title, artist: track.artist)
        }
        guard let (sanitized, count) = cleaned else {
            throw AutomationFailure(.invalidRequest, "Track does not have TTML lyrics to clean.", details: .object(["trackID": .string(id.uuidString)]))
        }
        func result(_ isCleaned: Bool, _ message: String, preview: String? = nil) -> AutomationLyricsCleanResult {
            AutomationLyricsCleanResult(trackID: id, cleaned: isCleaned, dryRun: dryRun, removedLines: count, message: message, preview: preview)
        }
        guard count > 0 else { return result(false, "Lyrics are already clean. No metadata noise lines found.") }
        guard !dryRun else { return result(true, "Preview only. \(count) preamble/trailing metadata line(s) will be stripped.", preview: sanitized) }
        let outcome = await call.session.applyLyrics(sanitized, to: id, force: true, expectedRevision: AutomationRevision.token(track.revision))
        return result(outcome.applied, outcome.applied ? "Successfully stripped \(count) metadata line(s) and synchronized lyrics start." : outcome.message)
    }

    private func refresh(_ call: AutomationCall) async throws -> AutomationLyricsRefreshResult {
        let ids = try call.parameters.uuidArray("trackIDs", required: true), force = try call.parameters.boolean("force", default: false)
        _ = try await call.records(ids)
        guard try !call.dryRun() else {
            return AutomationLyricsRefreshResult(applied: false, dryRun: true, selectedTrackIDs: ids,
                                                 message: "Preview only. The selected Tracks will be processed by the existing provider pipeline.")
        }
        guard let job = call.session.startLyricsRefreshJob(ids, force: force) else { throw AutomationFailure.jobNotAccepted }
        return AutomationLyricsRefreshResult(applied: true, dryRun: false, selectedTrackIDs: ids, job: AutomationJobProjection.makeJobSummary(job),
                                             message: "Lyrics refresh Job accepted; query jobs.get for progress and failures.")
    }
}
