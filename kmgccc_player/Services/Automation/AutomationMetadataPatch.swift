import Foundation
import MuciLibraryStore
import MuciModels
import MuciPlayer
import PlayerAutomationProtocol

/// The fields a client may write on one kind of thing, read from JSON into
/// the values a user's own edit writes. Reading what a song has now through
/// the same rules is what tells a change from a repeat.
nonisolated struct AutomationMetadataPatch: Sendable {
    enum Kind { case track, artist, album, playlist }

    enum Value: Sendable, Equatable {
        /// Cleared, or never set.
        case none
        case text(String)
        case list([String])
        case number(Double)
        case flag(Bool)
        case credits([CreditInput])
    }

    private enum Rule {
        case text, list, day, instant, flag, credits
        case number(ClosedRange<Double>)
        case integer(ClosedRange<Double>)
    }

    private static let bookkeeping: [String: Rule] = ["metadataSource": .text, "metadataFetchedAt": .instant, "metadataConfidence": .number(0...1)]
    private static let trackRules = bookkeeping.merging([
        "title": .text, "artist": .text, "album": .text, "albumArtist": .text, "description": .text, "genreTags": .list, "language": .text,
        "labelOrCompany": .text, "releaseDate": .day, "qqMusicSongMid": .text, "musicBrainzReleaseID": .text,
        "trackNumber": .integer(0...9999), "discNumber": .integer(0...999), "lyricsTimeOffsetMs": .number(-120_000...120_000), "artistCredits": .credits,
    ]) { $1 }
    private static let artistRules = bookkeeping.merging([
        "displayName": .text, "description": .text, "genreTags": .list, "region": .text, "foreignName": .text, "qqMusicSingerMid": .text,
    ]) { $1 }
    private static let albumRules = bookkeeping.merging([
        "displayTitle": .text, "description": .text, "year": .integer(0...9999), "releaseYear": .integer(0...9999), "releaseDate": .day, "albumType": .text,
        "genreTags": .list, "language": .text, "labelOrCompany": .text, "qqMusicAlbumMid": .text, "loudnessUnified": .flag,
    ]) { $1 }
    private static let playlistRules: [String: Rule] = ["name": .text, "description": .text]

    private(set) var values: [String: Value]

    init(_ kind: Kind, _ json: [String: AutomationJSONValue]) throws {
        let rules = switch kind {
        case .track: Self.trackRules
        case .artist: Self.artistRules
        case .album: Self.albumRules
        case .playlist: Self.playlistRules
        }
        values = [:]
        for (key, value) in json {
            guard let rule = rules[key] else { throw AutomationParameterError.invalidValue("patch.\(key)") }
            values[key] = try Self.value(value, rule, key)
        }
        // A song always has a title and an artist to show.
        if kind == .track {
            if values["title"] == Value.none { values["title"] = .text(String(localized: "library.unknown_title")) }
            if values["artist"] == Value.none { values["artist"] = .text(String(localized: "library.unknown_artist")) }
        }
    }

    private init(values: [String: Value]) { self.values = values }

    private static func value(_ json: AutomationJSONValue, _ rule: Rule, _ key: String) throws -> Value {
        if json == .null { return .none }
        func invalid(_ expected: String) -> AutomationParameterError { .invalidType(key, expected: expected) }
        switch rule {
        case .text:
            guard case .string(let text) = json else { throw invalid("string or null") }
            return text.isEmpty ? .none : .text(text)
        case .list:
            guard case .array(let items) = json else { throw invalid("array of strings or null") }
            let list = try items.map { item -> String in
                guard case .string(let text) = item else { throw invalid("array of strings or null") }
                return text
            }
            return list.isEmpty ? .none : .list(list)
        case .day:
            guard case .string(let text) = json else { throw invalid("ISO-8601 string or null") }
            guard let day = TrackEditValues.releaseDate(text) ?? TrackEditValues.date(text).map(TrackEditValues.day) else { throw AutomationParameterError.invalidValue(key) }
            return .text(day)
        case .instant:
            guard case .string(let text) = json else { throw invalid("ISO-8601 string or null") }
            guard let date = TrackEditValues.date(text) else { throw AutomationParameterError.invalidValue(key) }
            return .text(date.formatted(.iso8601))
        case .flag:
            guard case .boolean(let flag) = json else { throw invalid("boolean or null") }
            return .flag(flag)
        case .number(let range), .integer(let range):
            guard case .number(let number) = json else { throw invalid("number or null") }
            guard number.isFinite, range.contains(number) else { throw AutomationParameterError.outOfRange(key) }
            if case .integer = rule, number.rounded() != number { throw AutomationParameterError.invalidValue(key) }
            return .number(number)
        case .credits:
            guard case .array(let items) = json else { throw invalid("array of credit objects or null") }
            guard items.count <= 500 else { throw AutomationParameterError.outOfRange(key) }
            return .credits(try items.map { try credit($0, key) })
        }
    }

    private static func credit(_ json: AutomationJSONValue, _ key: String) throws -> CreditInput {
        guard case .object(let object) = json else { throw AutomationParameterError.invalidType(key, expected: "array of credit objects") }
        guard case .string(let name)? = object["displayName"], !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AutomationParameterError.invalidValue("\(key).displayName")
        }
        var canonical: String?
        switch object["canonicalName"] {
        case nil, .null?: break
        case .string(let text)?: canonical = text
        default: throw AutomationParameterError.invalidType("\(key).canonicalName", expected: "string or null")
        }
        var role = TrackCreditRole.primary
        if let value = object["role"] {
            guard case .string(let text) = value, let known = TrackCreditRole(rawValue: text) else { throw AutomationParameterError.invalidValue("\(key).role") }
            role = known
        }
        return CreditInput(name: name, role: role.rawValue, canonicalName: canonical)
    }

    // MARK: What is there now

    static func current(_ track: TrackRecord) -> Self {
        let fields = AutomationLibraryQueries.document(track).fields
        var values: [String: Value] = [:]
        for (key, json) in fields { if let rule = trackRules[key] { values[key] = (try? value(json, rule, key)) ?? Value.none } }
        // A year alone stays a year, so writing a document back changes nothing.
        if let day = track.releaseDate.flatMap(TrackEditValues.releaseDate) { values["releaseDate"] = .text(day) }
        if track.lyricsOffsetMs == 0 { values["lyricsTimeOffsetMs"] = Value.none }
        if track.credits.isEmpty { values["artistCredits"] = Value.none }
        return Self(values: values)
    }

    private static func bookkeeping(_ source: String?, _ fetchedAt: String?, _ confidence: Double?) -> [String: Value] {
        ["metadataSource": text(source), "metadataFetchedAt": text(fetchedAt.flatMap { TrackEditValues.date($0) }?.formatted(.iso8601)),
         "metadataConfidence": confidence.map { .number($0) } ?? .none]
    }

    private static func text(_ text: String?) -> Value { text.flatMap { $0.isEmpty ? nil : .text($0) } ?? .none }

    static func current(_ artist: ArtistRecord) -> Self {
        Self(values: bookkeeping(artist.metadataSource, artist.metadataFetchedAt, artist.metadataConfidence).merging([
            "displayName": text(artist.displayName), "description": text(artist.description), "genreTags": artist.genreTags.isEmpty ? .none : .list(artist.genreTags),
            "region": text(artist.region), "foreignName": text(artist.foreignName), "qqMusicSingerMid": text(artist.qqMusicSingerMid),
        ]) { $1 })
    }

    private static func number(_ number: Int?) -> Value { number.map { .number(Double($0)) } ?? .none }

    static func current(_ album: AlbumRecord) -> Self {
        var values = bookkeeping(album.metadataSource, album.metadataFetchedAt, album.metadataConfidence)
        values["displayTitle"] = text(album.title)
        values["description"] = text(album.description)
        values["year"] = number(album.year)
        values["releaseYear"] = number(album.releaseYear)
        values["releaseDate"] = text(album.releaseDate.flatMap(TrackEditValues.releaseDate))
        values["albumType"] = text(album.albumType)
        values["genreTags"] = album.genreTags.isEmpty ? Value.none : .list(album.genreTags)
        values["language"] = text(album.language)
        values["labelOrCompany"] = text(album.labelOrCompany)
        values["qqMusicAlbumMid"] = text(album.qqMusicAlbumMid)
        values["loudnessUnified"] = album.loudnessUnified.map { .flag($0) } ?? Value.none
        return Self(values: values)
    }

    static func current(_ playlist: PlaylistRecord) -> Self {
        Self(values: ["name": text(playlist.name), "description": text(playlist.description)])
    }

    /// Only what differs from `current`.
    func changing(_ current: Self) -> Self {
        Self(values: values.filter { key, value in
            // Playlist, artist and album names cannot be taken away.
            if value == Value.none, ["name", "displayName", "displayTitle"].contains(key) { return false }
            return !Self.isSame(value, current.values[key] ?? Value.none, key)
        })
    }

    private static func isSame(_ new: Value, _ old: Value, _ key: String) -> Bool {
        if key == "lyricsTimeOffsetMs" {
            func number(_ value: Value) -> Double { if case .number(let number) = value { number.rounded() } else { 0 } }
            return number(new) == number(old)
        }
        guard case .credits(let new) = new, case .credits(let old) = old else { return new == old }
        func names(_ credits: [CreditInput]) -> [[String]] { credits.map { [$0.name, $0.role] } }
        return names(new) == names(old) && zip(new, old).allSatisfy { $0.canonicalName == nil || $0.canonicalName == $1.canonicalName }
    }

    /// Without the fields this thing already has a value for, or that its
    /// user decided.
    func filling(_ current: Self, userFields: Set<String>) -> Self {
        Self(values: values.filter { key, value in
            value != Value.none && !userFields.contains(key) && (current.values[key] ?? Value.none) == Value.none
        })
    }

    var isEmpty: Bool { values.isEmpty }
    var fields: [String] { values.keys.sorted() }
    func text(_ key: String) -> String? { if case .text(let text)? = values[key] { text } else { nil } }

    // MARK: Edits

    private static func fieldValue(_ value: Value) -> FieldValue? {
        switch value {
        case .none, .credits: nil
        case .text(let text): .text(text)
        case .list(let list): .textList(list)
        case .number(let number): .real(number)
        case .flag(let flag): .flag(flag)
        }
    }

    var trackEdit: TrackEdit {
        var edit = TrackEdit()
        for (key, value) in values {
            switch key {
            case "qqMusicSongMid": edit.externalIDs["qqmusic"] = .some(text(key))
            case "artistCredits": if case .credits(let credits) = value { edit.credits = .some(credits) } else { edit.credits = .some(nil) }
            case "lyricsTimeOffsetMs": if case .number(let number) = value { edit.values[.lyricsTimeOffsetMs] = .some(.integer(Int64(number.rounded()))) } else {
                edit.values[.lyricsTimeOffsetMs] = .some(.integer(0))
            }
            default: edit.values[MetadataField(rawValue: key)] = .some(Self.fieldValue(value))
            }
        }
        return edit
    }

    /// An artist's or album's values; its new name is written beside them.
    var entityEdit: (name: String?, edit: EntityEdit) {
        var edit = EntityEdit()
        for (key, value) in values {
            switch key {
            case "displayName", "displayTitle": break
            case "qqMusicSingerMid", "qqMusicAlbumMid": edit.externalIDs["qqmusic"] = .some(text(key))
            case "loudnessUnified": if case .flag(let flag) = value { edit.loudnessUnified = .some(flag) } else { edit.loudnessUnified = .some(nil) }
            // The year an album shows is its release year.
            case "year" where values["releaseYear"] != nil: break
            case "year", "releaseYear":
                if case .number(let number) = value { edit.values[.releaseYear] = .some(.integer(Int64(number))) } else { edit.values[.releaseYear] = .some(nil) }
            default: edit.values[MetadataField(rawValue: key)] = .some(Self.fieldValue(value))
            }
        }
        return (text("displayName") ?? text("displayTitle"), edit)
    }
}

/// Which of the named things a write reached.
nonisolated struct AutomationWriteOutcome: Sendable {
    var updated: [UUID] = []
    var skipped: [UUID] = []
    var conflicted: [UUID] = []
}

extension StoreLibrarySession {
    /// Writes one edit to these songs at once. A song that is no longer as
    /// the client (or this call) saw it is left out; `revisions` are the
    /// client's tokens.
    func applyTrackEdit(_ edit: TrackEdit, to tracks: [TrackRecord], revisions: [UUID: String] = [:]) async throws -> AutomationWriteOutcome {
        var outcome = AutomationWriteOutcome(), open: [TrackRecord] = []
        for track in tracks {
            let id = AutomationLibraryQueries.uuid(track.id)
            if let expected = revisions[id], expected != AutomationRevision.token(track.revision) { outcome.conflicted.append(id) } else { open.append(track) }
        }
        while !open.isEmpty {
            let expected = open.map { LibraryRevision(.track, $0.id, $0.revision) }, ids = open.map(\.id)
            do {
                _ = try await write { store in try await store.expecting(expected) { try await store.applyTrackEdit(ids, edit) } }
                outcome.updated += ids.map(AutomationLibraryQueries.uuid)
                break
            } catch CommandError.changed(let changed, _) {
                outcome.conflicted.append(AutomationLibraryQueries.uuid(changed.id))
                open.removeAll { $0.id == changed.id }
            }
        }
        return outcome
    }
}
