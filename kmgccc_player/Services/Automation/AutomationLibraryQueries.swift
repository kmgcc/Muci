import CryptoKit
import Foundation
import MuciLibraryStore
import PlayerAutomationProtocol

/// What clients ask in JSON, as the library's own queries, and its records
/// as the types clients read.
nonisolated enum AutomationLibraryQueries {
    // MARK: Filters

    static let maximumSelectionCount = 10_000

    static func predicate(_ filter: AutomationJSONValue) throws -> TrackPredicate {
        var visited = 0
        return try predicate(filter, depth: 0, visited: &visited)
    }

    private static func predicate(_ filter: AutomationJSONValue, depth: Int, visited: inout Int) throws -> TrackPredicate {
        guard depth <= 8, visited < 256 else { throw AutomationParameterError.outOfRange("filter.complexity") }
        guard case .object(let values) = filter, values.count <= 64 else {
            throw AutomationParameterError.invalidType("filter", expected: "bounded object")
        }
        visited += 1
        var parts: [TrackPredicate] = []
        for (key, value) in values.sorted(by: { $0.key < $1.key }) {
            switch key {
            case "all", "any":
                guard case .array(let children) = value, children.count <= 100, key != "any" || !children.isEmpty else {
                    throw AutomationParameterError.invalidType("filter.\(key)", expected: "bounded array of filters")
                }
                let nested = try children.map { try predicate($0, depth: depth + 1, visited: &visited) }
                parts.append(key == "all" ? .all(nested) : .any(nested))
            case "not": parts.append(.not(try predicate(value, depth: depth + 1, visited: &visited)))
            case "id": parts.append(.ids([try id(value, key)]))
            case "sourceID": parts.append(.source(try id(value, key)))
            case "playlistID": parts.append(.playlist(try id(value, key)))
            case "ids":
                guard case .array(let ids) = value, ids.count <= maximumSelectionCount else {
                    throw AutomationParameterError.invalidType("filter.ids", expected: "bounded array of UUID strings")
                }
                parts.append(.ids(try ids.map { try id($0, key) }))
            case "text": parts.append(.text(try text(value, key)))
            case "titleContains": parts.append(.contains(.title, try text(value, key)))
            case "artistContains": parts.append(.contains(.artist, try text(value, key)))
            case "albumContains": parts.append(.contains(.album, try text(value, key)))
            case "genreContains": parts.append(.contains(.genre, try text(value, key)))
            case "codec": parts.append(.format(.codec, try text(value, key)))
            case "format": parts.append(.format(.format, try text(value, key)))
            case "availability":
                guard case .string(let raw) = value, TrackAvailability(rawValue: raw) != nil else { throw invalid(key) }
                parts.append(.availability(raw))
            case "missing":
                let missing = TrackPredicate.availability(TrackAvailability.missing.rawValue)
                parts.append(try flag(value, key) ? missing : .not(missing))
            case "hasLyrics": parts.append(.hasLyrics(try flag(value, key)))
            case "hasArtwork": parts.append(.hasArtwork(try flag(value, key)))
            case "hasMotionArtwork": parts.append(.hasMotion(try flag(value, key)))
            case "motionArtworkUserSelected": parts.append(.motionIsUserSelected(try flag(value, key)))
            case "lyricsStatus":
                guard case .string(let status) = value, status == "none" || LyricsKind(rawValue: status) != nil else { throw invalid(key) }
                parts.append(.lyrics(LyricsKind(rawValue: status)))
            case "addedAfter": parts.append(.number(.addedAt, .above, try milliseconds(value, key)))
            case "addedBefore": parts.append(.number(.addedAt, .below, try milliseconds(value, key)))
            case "lastPlayedAfter": parts.append(.number(.lastPlayedAt, .above, try milliseconds(value, key)))
            case "lastPlayedBefore": parts.append(.number(.lastPlayedAt, .below, try milliseconds(value, key)))
            case "releaseAfter": parts.append(.released(.above, TrackEditValues.day(try date(value, key))))
            case "releaseBefore": parts.append(.released(.below, TrackEditValues.day(try date(value, key))))
            case "durationMin": parts.append(.number(.durationMs, .atLeast, try number(value, key) * 1000))
            case "durationMax": parts.append(.number(.durationMs, .atMost, try number(value, key) * 1000))
            case "metadataConfidenceMin": parts.append(.number(.metadataConfidence, .atLeast, try number(value, key, in: 0...1)))
            case "totalPlayedSecondsMin":
                parts.append(.number(.totalPlayedMs, .atLeast, try number(value, key, in: 0...Double.greatestFiniteMagnitude) * 1000))
            case "preferenceScoreMin": parts.append(.number(.preferenceScore, .atLeast, try number(value, key)))
            case "likeState":
                guard case .string(let raw) = value, let state = LikeState(rawValue: raw) else { throw invalid(key) }
                parts.append(.like(state))
            case "playCountMin": parts.append(.number(.playCount, .atLeast, try count(value, key)))
            case "playCountMax": parts.append(.number(.playCount, .atMost, try count(value, key)))
            case "completePlayCountMin": parts.append(.number(.completePlayCount, .atLeast, try count(value, key)))
            case "skipCountMin": parts.append(.number(.skipCount, .atLeast, try count(value, key)))
            case "sampleRateHz": parts.append(.number(.sampleRate, .equal, try count(value, key, above: 0)))
            case "bitDepth": parts.append(.number(.bitDepth, .equal, try count(value, key, above: 0)))
            default: throw invalid(key)
            }
        }
        return parts.count == 1 ? parts[0] : .all(parts)
    }

    private static func invalid(_ key: String) -> AutomationParameterError { .invalidValue("filter.\(key)") }

    private static func id(_ value: AutomationJSONValue, _ key: String) throws -> String {
        guard case .string(let raw) = value, let id = UUID(uuidString: raw) else { throw invalid(key) }
        return id.uuidString
    }

    private static func text(_ value: AutomationJSONValue, _ key: String) throws -> String {
        guard case .string(let text) = value, text.count <= 1_000 else {
            throw AutomationParameterError.invalidType("filter.\(key)", expected: "string up to 1000 characters")
        }
        return text
    }

    private static func flag(_ value: AutomationJSONValue, _ key: String) throws -> Bool {
        guard case .boolean(let flag) = value else { throw AutomationParameterError.invalidType("filter.\(key)", expected: "boolean") }
        return flag
    }

    private static func number(_ value: AutomationJSONValue, _ key: String, in range: ClosedRange<Double>? = nil) throws -> Double {
        guard case .number(let number) = value, number.isFinite else {
            throw AutomationParameterError.invalidType("filter.\(key)", expected: "finite number")
        }
        guard range?.contains(number) ?? true else { throw AutomationParameterError.outOfRange("filter.\(key)") }
        return number
    }

    private static func count(_ value: AutomationJSONValue, _ key: String, above minimum: Double = -1) throws -> Double {
        guard case .number(let number) = value, number.isFinite, number > minimum, number.rounded() == number else { throw invalid(key) }
        return number
    }

    private static func date(_ value: AutomationJSONValue, _ key: String) throws -> Date {
        guard case .string(let raw) = value, let date = ISO8601DateFormatter().date(from: raw) else { throw invalid(key) }
        return date
    }

    private static func milliseconds(_ value: AutomationJSONValue, _ key: String) throws -> Double {
        try date(value, key).timeIntervalSince1970 * 1000
    }

    static func ordering(_ values: [AutomationJSONValue]) throws -> [TrackOrdering] {
        try values.enumerated().map { index, value in
            guard case .object(let object) = value, case .string(let field)? = object["field"] else {
                throw AutomationParameterError.invalidValue("sort[\(index)]")
            }
            var direction = "asc"
            if case .string(let raw)? = object["direction"] { direction = raw }
            guard direction == "asc" || direction == "desc" else { throw AutomationParameterError.invalidValue("sort[\(index)].direction") }
            guard let key = TrackOrdering.Key(rawValue: field) else { throw AutomationParameterError.invalidValue("sort[\(index)].field") }
            return TrackOrdering(key, descending: direction == "desc")
        }
    }

    // MARK: Selections

    static func selectionRevision(libraryID: UUID, trackIDs: [UUID]) -> String {
        digest("selection-v1-", Data(([libraryID.uuidString] + trackIDs.map(\.uuidString)).joined(separator: "\n").utf8))
    }

    /// The playlists that follow a source.
    static func bindings(_ source: SourceRow) -> [AutomationSourceBinding] {
        source.bindings.map { binding in
            AutomationSourceBinding(id: uuid(binding.id), sourceID: uuid(source.id), sourceName: source.displayName, playlistID: uuid(binding.playlistID),
                                    playlistName: binding.playlistName, relativePath: binding.relativePath, monitorPolicy: binding.monitorPolicy)
        }
    }

    static func digest(_ prefix: String, _ data: Data) -> String {
        prefix + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// A saved selection as it is now: a dynamic one is asked again.
    static func resolve(_ snapshot: AutomationSelectionSnapshot, in store: LibraryStore) throws -> (summary: AutomationSelectionSummary, trackIDs: [UUID]) {
        guard let filter = snapshot.filter else { return (snapshot.summary, snapshot.trackIDs) }
        let ids = try store.trackIDs(matching: try predicate(filter)).value.compactMap(UUID.init(uuidString:))
        guard ids.count <= maximumSelectionCount else { throw AutomationParameterError.outOfRange("filter.resultCount") }
        let summary = AutomationSelectionSummary(
            id: snapshot.summary.id, name: snapshot.summary.name, trackCount: ids.count,
            revision: selectionRevision(libraryID: snapshot.libraryID, trackIDs: ids),
            createdAt: snapshot.summary.createdAt, expiresAt: snapshot.summary.expiresAt, isDynamic: true)
        return (summary, ids)
    }

    static func revisions(_ values: [String: AutomationJSONValue]?) throws -> [UUID: String] {
        var result: [UUID: String] = [:]
        for (rawID, value) in values ?? [:] {
            guard let id = UUID(uuidString: rawID), case .string(let revision) = value, !revision.isEmpty else {
                throw AutomationParameterError.invalidValue("expectedRevisions")
            }
            result[id] = revision
        }
        return result
    }

    /// The revision of a list of songs. With listening in it, every play
    /// changes it; without, only the songs and playlists do.
    static func libraryRevision(_ store: LibraryStore, includesListening: Bool = false) throws -> String {
        AutomationRevision.token(includesListening ? try store.changeSeq() : try store.contentRevision())
    }

    /// The asked revision must be the one now shown.
    static func expect(_ expected: String?, is actual: String, message: String = "The library changed since it was queried.") throws {
        if let expected, expected != actual { throw AutomationFailure.conflict(expected: expected, actual: actual, message: message) }
    }

    // MARK: Results

    /// `shuffleWeights` (of `AutomationTrackPreferenceQuery`) adds the statistics.
    static func summary(_ track: TrackRecord, root: URL, includesPath: Bool = true, shuffleWeights: [String: Double]? = nil) -> AutomationTrackSummary {
        AutomationTrackSummary(
            id: uuid(track.id),
            title: track.title,
            artist: track.artist,
            album: track.album,
            duration: Double(track.durationMs) / 1000,
            availability: track.availability,
            addedAt: date(track.addedAt),
            importedAt: track.importedAt.map(date),
            embeddedMetadataSnapshot: embedded(track),
            sourceMemberships: memberships(track).map { AutomationTrackSourceMembership(sourceID: $0.source, relativePath: $0.path) },
            artistCredits: track.credits.map {
                AutomationTrackCredit(id: uuid($0.artistID), displayName: $0.name, canonicalName: $0.canonicalName ?? $0.name, role: $0.role)
            },
            albumArtist: track.albumArtist,
            userDescription: track.description,
            genreTags: track.genreTags,
            language: track.language,
            labelOrCompany: track.labelOrCompany,
            releaseDate: track.releaseDate.flatMap(releaseDate),
            trackNumber: track.trackNumber,
            discNumber: track.discNumber,
            qqMusicSongMid: track.qqMusicSongMid,
            metadataSource: track.metadataSource,
            metadataFetchedAt: track.metadataFetchedAt.flatMap { TrackEditValues.date($0) },
            metadataConfidence: track.metadataConfidence,
            musicBrainzReleaseID: track.musicBrainzReleaseID,
            lyricsTimeOffsetMs: Double(track.lyricsOffsetMs),
            lyricsStatus: status(track.lyrics),
            artworkAvailable: track.artworkHash != nil,
            artworkFileName: fileName(track.artworkHash, track.artworkExt),
            motionArtworkAvailable: track.hasMotion,
            motionArtworkUserSelected: track.motionIsUserSelected,
            format: track.format,
            codec: track.codec,
            sampleRateHz: track.sampleRate.map { Int($0) },
            bitDepth: track.bitDepth,
            channelCount: track.channels,
            filePath: includesPath ? path(track, root: root) : nil,
            playlistIDs: track.playlistIDs.map(uuid).sorted { $0.uuidString < $1.uuidString },
            preferenceStats: shuffleWeights.map { AutomationTrackPreferenceQuery.summary(track.stats, shuffleWeight: $0[track.id] ?? 1) }
        )
    }

    private static func embedded(_ track: TrackRecord) -> AutomationEmbeddedMetadataSnapshot? {
        guard !track.embedded.isEmpty else { return nil }
        func text(_ field: String) -> String? {
            switch track.embedded[field] {
            case .text(let text): text
            case .integer(let number): String(number)
            default: nil
            }
        }
        func number(_ field: String) -> Int? {
            switch track.embedded[field] {
            case .integer(let number): Int(number)
            case .text(let text): Int(text.prefix(4))
            default: nil
            }
        }
        var compilation: Bool?
        switch track.embedded["compilation"] {
        case .flag(let flag): compilation = flag
        case .integer(let number): compilation = number != 0
        default: break
        }
        return AutomationEmbeddedMetadataSnapshot(
            title: text("title"), artistDisplay: text("artist"), album: text("album"), albumArtist: text("albumArtist"),
            releaseYear: number("releaseYear") ?? number("releaseDate"), compilation: compilation, musicBrainzReleaseID: text("musicBrainzReleaseID"),
            durationSeconds: Double(track.durationMs) / 1000, capturedAt: date(track.embeddedAt ?? track.addedAt))
    }

    static func summary(_ playlist: PlaylistRecord) -> AutomationPlaylistSummary {
        let file = fileName(playlist.artworkHash, playlist.artworkExt)
        return AutomationPlaylistSummary(
            id: uuid(playlist.id), name: playlist.name, description: playlist.description ?? "", createdAt: date(playlist.createdAt ?? 0),
            trackCount: playlist.trackCount, totalDuration: Double(playlist.durationMs) / 1000, revision: AutomationRevision.token(playlist.revision),
            artworkAvailable: file != nil, artworkSource: playlist.artworkMode, artworkFileName: file,
            artworkRevision: file == nil ? nil : playlist.artworkHash)
    }

    static func metadata(_ artist: ArtistRecord) -> AutomationArtistMetadata {
        AutomationArtistMetadata(
            id: uuid(artist.id), canonicalName: artist.canonicalName, displayName: artist.displayName,
            createdAt: date(artist.createdAt ?? 0), updatedAt: date(artist.updatedAt ?? artist.createdAt ?? 0),
            description: artist.description, genreTags: artist.genreTags, region: artist.region, foreignName: artist.foreignName,
            qqMusicSingerMid: artist.qqMusicSingerMid, metadataSource: artist.metadataSource,
            metadataFetchedAt: artist.metadataFetchedAt.flatMap { TrackEditValues.date($0) }, metadataConfidence: artist.metadataConfidence,
            artworkAvailable: artist.artworkHash != nil, artworkFileName: fileName(artist.artworkHash, artist.artworkExt),
            trackCount: artist.trackCount, albumCount: artist.albumCount, totalDuration: Double(artist.durationMs) / 1000,
            isOrphaned: artist.trackCount == 0, revision: AutomationRevision.token(artist.revision))
    }

    static func metadata(_ album: AlbumRecord, loudness: LoudnessAlbumJudgement? = nil) -> AutomationAlbumMetadata {
        AutomationAlbumMetadata(
            id: uuid(album.id), canonicalKey: album.canonicalKey, displayTitle: album.title,
            createdAt: date(album.createdAt ?? 0), updatedAt: date(album.updatedAt ?? album.createdAt ?? 0),
            primaryArtistCanonicalName: album.primaryArtistCanonicalName, primaryArtistDisplayName: album.artist, description: album.description,
            year: album.year, releaseYear: album.releaseYear, releaseDate: album.releaseDate.flatMap(releaseDate), albumType: album.albumType,
            genreTags: album.genreTags, language: album.language, labelOrCompany: album.labelOrCompany, qqMusicAlbumMid: album.qqMusicAlbumMid,
            metadataSource: album.metadataSource, metadataFetchedAt: album.metadataFetchedAt.flatMap { TrackEditValues.date($0) },
            metadataConfidence: album.metadataConfidence, artworkAvailable: album.artworkHash != nil,
            artworkFileName: fileName(album.artworkHash, album.artworkExt), trackCount: album.trackCount,
            totalDuration: Double(album.durationMs) / 1000, isOrphaned: album.trackCount == 0, revision: AutomationRevision.token(album.revision),
            loudnessUnified: album.loudnessUnified, loudnessUnifiedAutomatically: loudness?.automaticallyUnifies, loudnessExclusion: loudness?.automaticExclusion?.rawValue)
    }

    /// The editable fields of a song as `metadata.export` writes them and
    /// `metadata.import` reads them back.
    static func document(_ track: TrackRecord) -> AutomationMetadataDocumentTrack {
        func text(_ value: String?) -> AutomationJSONValue { value.map(AutomationJSONValue.string) ?? .null }
        func day(_ value: Date?) -> AutomationJSONValue { value.map { .string(ISO8601DateFormatter().string(from: $0)) } ?? .null }
        func number(_ value: Int?) -> AutomationJSONValue { value.map { .number(Double($0)) } ?? .null }
        return AutomationMetadataDocumentTrack(
            id: uuid(track.id), revision: AutomationRevision.token(track.revision), title: track.title, artist: track.artist, album: track.album,
            duration: Double(track.durationMs) / 1000,
            fields: [
                "title": .string(track.title),
                "artist": .string(track.artist),
                "album": .string(track.album),
                "albumArtist": text(track.albumArtist),
                "description": .string(track.description),
                "genreTags": .array(track.genreTags.map(AutomationJSONValue.string)),
                "language": .string(track.language),
                "labelOrCompany": .string(track.labelOrCompany),
                "releaseDate": day(track.releaseDate.flatMap(releaseDate)),
                "trackNumber": number(track.trackNumber),
                "discNumber": number(track.discNumber),
                "qqMusicSongMid": text(track.qqMusicSongMid),
                "metadataSource": text(track.metadataSource),
                "metadataFetchedAt": day(track.metadataFetchedAt.flatMap { TrackEditValues.date($0) }),
                "metadataConfidence": track.metadataConfidence.map(AutomationJSONValue.number) ?? .null,
                "musicBrainzReleaseID": text(track.musicBrainzReleaseID),
                "lyricsTimeOffsetMs": .number(Double(track.lyricsOffsetMs)),
                "artistCredits": .array(track.credits.map { credit in
                    .object(["id": .string(credit.artistID), "displayName": .string(credit.name), "canonicalName": text(credit.canonicalName),
                             "role": .string(credit.role)])
                }),
            ])
    }

    // MARK: Values

    static func uuid(_ id: String) -> UUID { UUID(uuidString: id) ?? UUID() }

    static func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }

    /// "yyyy-MM-dd", or a year as its first day.
    static func releaseDate(_ text: String) -> Date? {
        TrackEditValues.date(fromDay: text) ?? (text.count == 4 ? TrackEditValues.date(fromDay: text + "-01-01") : nil)
    }

    static func fileName(_ hash: String?, _ ext: String?) -> String? {
        hash.map { hash in ext.flatMap { $0.isEmpty ? nil : "\(hash).\($0)" } ?? hash }
    }

    /// Where the song's file is, or was when last seen.
    static func path(_ track: TrackRecord, root: URL) -> String {
        if let managed = track.locations.first?.managedPath { return root.appendingPathComponent("Media/" + managed).path }
        return track.path
    }

    static func memberships(_ track: TrackRecord) -> [(source: UUID, path: String)] {
        track.locations.compactMap { place in place.sourceID.flatMap(UUID.init(uuidString:)).map { ($0, place.relativePath ?? "") } }
            .sorted { $0.source != $1.source ? $0.source.uuidString < $1.source.uuidString : $0.path < $1.path }
    }

    static func status(_ lyrics: LyricsKind?) -> String { lyrics?.rawValue ?? "none" }

    /// v1's order of lyrics: timed words, then timed lines, then the rest.
    static func quality(_ kind: LyricsKind?) -> Int {
        switch kind {
        case .wordSynced: 2
        case .lineSynced: 1
        case .plain, nil: 0
        }
    }
}
