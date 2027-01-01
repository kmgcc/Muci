import Foundation
import GRDB

// design §9: the package's write commands. One command, one write
// transaction, one change batch. The App never writes SQL.

/// Where a written value came from (design §5.5). Every write names it:
/// commands have no default source.
public struct ValueSource: Sendable, Hashable {
    /// `legacy` and `unknown` belong to the migration and are not offered here.
    public enum Origin: String, Sendable, Hashable {
        case user, userFile = "user_file", embedded, localFile = "local_file", network, inferred, generated
    }

    public var origin: Origin
    /// The user decided this value: automatic flows never replace it.
    public var userSelected: Bool
    public var provider: String
    public var providerItemID: String?
    public var sourceURL: String?
    public var confidence: Double?
    public var matchKind: String?
    public var recordedAt: Int64

    public init(origin: Origin, userSelected: Bool, provider: String = "", providerItemID: String? = nil, sourceURL: String? = nil,
                confidence: Double? = nil, matchKind: String? = nil, recordedAt: Int64) {
        self.origin = origin
        self.userSelected = userSelected
        self.provider = provider
        self.providerItemID = providerItemID
        self.sourceURL = sourceURL
        self.confidence = confidence
        self.matchKind = matchKind
        self.recordedAt = recordedAt
    }

    /// Typed or edited by the user in Muci.
    public static func user(at time: Int64) -> ValueSource {
        ValueSource(origin: .user, userSelected: true, recordedAt: time)
    }

    /// Read from the audio file's tags.
    public static func embedded(at time: Int64) -> ValueSource {
        ValueSource(origin: .embedded, userSelected: false, recordedAt: time)
    }

    /// A network result: automatic, or picked by the user from search results.
    public static func network(provider: String, itemID: String? = nil, url: String? = nil, confidence: Double? = nil,
                               matchKind: String? = nil, userSelected: Bool = false, at time: Int64) -> ValueSource {
        ValueSource(origin: .network, userSelected: userSelected, provider: provider, providerItemID: itemID, sourceURL: url,
                    confidence: confidence, matchKind: matchKind, recordedAt: time)
    }

    /// Inferred from a file or folder name.
    public static func inferred(provider: String, confidence: Double? = nil, at time: Int64) -> ValueSource {
        ValueSource(origin: .inferred, userSelected: false, provider: provider, confidence: confidence, recordedAt: time)
    }

    /// A local file the user picked (artwork image, lyrics file, motion video).
    public static func userFile(path: String?, at time: Int64) -> ValueSource {
        ValueSource(origin: .userFile, userSelected: true, sourceURL: path, recordedAt: time)
    }

    /// A local file found automatically (a lyrics file next to the audio).
    public static func localFile(path: String?, at time: Int64) -> ValueSource {
        ValueSource(origin: .localFile, userSelected: false, sourceURL: path, recordedAt: time)
    }

    /// Made by the program (a generated playlist cover).
    public static func generated(provider: String = "", at time: Int64) -> ValueSource {
        ValueSource(origin: .generated, userSelected: false, provider: provider, recordedAt: time)
    }

    var selectedBy: String { userSelected ? "user" : "auto" }

    /// design §5.5 table: who may decide each origin.
    func validate() throws {
        switch origin {
        case .user, .userFile:
            guard userSelected else { throw CommandError.invalid("\(origin.rawValue) values are always the user's choice") }
        case .localFile, .inferred, .generated:
            guard !userSelected else { throw CommandError.invalid("\(origin.rawValue) values are always automatic") }
        case .embedded, .network:
            break
        }
    }

    static let columns = "origin, selected_by, provider, provider_item_id, source_url, confidence, match_kind, recorded_at, raw_source"
    static let placeholders = "?, ?, ?, ?, ?, ?, ?, ?, NULL"
    var arguments: [(any DatabaseValueConvertible)?] {
        [origin.rawValue, selectedBy, provider, providerItemID, sourceURL, confidence, matchKind, recordedAt]
    }
}

/// A metadata value. `nil` where a value is expected means "empty": for a
/// user source, the user cleared the field on purpose (design §5.1).
public enum FieldValue: Sendable, Hashable {
    case text(String)
    case integer(Int64)
    case real(Double)
    case flag(Bool)
    case textList([String])

    var databaseValue: DatabaseValue {
        switch self {
        case .text(let text): text.databaseValue
        case .integer(let number): number.databaseValue
        case .real(let number): number.databaseValue
        case .flag(let flag): flag.databaseValue
        case .textList(let list):
            String(decoding: (try? JSONEncoder().encode(list)) ?? Data("[]".utf8), as: UTF8.self).databaseValue
        }
    }
}

/// A metadata field name (the names the migration writes).
public struct MetadataField: RawRepresentable, Hashable, Sendable, ExpressibleByStringLiteral {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { rawValue = value }

    public static let title: MetadataField = "title"
    public static let artist: MetadataField = "artist"
    public static let album: MetadataField = "album"
    public static let albumArtist: MetadataField = "albumArtist"
    public static let releaseDate: MetadataField = "releaseDate"
    public static let releaseYear: MetadataField = "releaseYear"
    public static let genreTags: MetadataField = "genreTags"
    public static let trackNumber: MetadataField = "trackNumber"
    public static let discNumber: MetadataField = "discNumber"
    public static let lyricsTimeOffsetMs: MetadataField = "lyricsTimeOffsetMs"
    public static let compilation: MetadataField = "compilation"
    public static let musicBrainzReleaseID: MetadataField = "musicBrainzReleaseID"
    /// The user's drag assignment of a track to an album (canonical key).
    public static let albumGroupKey: MetadataField = "albumGroupKey"
    public static let description: MetadataField = "description"
    public static let language: MetadataField = "language"
    public static let labelOrCompany: MetadataField = "labelOrCompany"
    public static let metadataSource: MetadataField = "metadataSource"
}

public enum CommandError: Error, Equatable {
    case notFound(String)
    case invalid(String)
    /// Something else changed the entity since it was read.
    case changed(LibraryRevision, actual: Int64)
}

/// What a caller last saw of an entity. A write inside `expecting` checks it
/// in its own transaction, so a change in between is never overwritten.
public struct LibraryRevision: Sendable, Hashable {
    public enum Kind: String, Sendable { case track, album, artist, playlist, source }

    public var kind: Kind
    public var id: String
    public var revision: Int64

    public init(_ kind: Kind, _ id: String, _ revision: Int64) {
        self.kind = kind
        self.id = id
        self.revision = revision
    }

    @TaskLocal static var expected: [LibraryRevision] = []

    static func check(_ db: Database, _ expected: [LibraryRevision]) throws {
        for item in expected {
            guard let actual = try Int64.fetchOne(db, sql: "SELECT updated_seq FROM \(item.kind.rawValue) WHERE id = ?", arguments: [item.id]) else {
                throw CommandError.notFound(item.id)
            }
            guard actual == item.revision else { throw CommandError.changed(item, actual: actual) }
        }
    }
}

extension LibraryStore {
    /// Runs one command that only applies while these entities are as the
    /// caller saw them.
    public func expecting<Value>(_ revisions: [LibraryRevision], isolation: isolated (any Actor)? = #isolation,
                                 _ command: () async throws -> Value) async throws -> Value {
        try await LibraryRevision.$expected.withValue(revisions, operation: command)
    }
}

/// What a command body has while its transaction is open.
struct CommandContext {
    let seq: Int64
    let now: Int64
    var batch: LibraryChangeBatch
    /// Something was noted that no reader sees: kept without a change batch.
    var keepsRecords = false

    init(seq: Int64, now: Int64) {
        self.seq = seq
        self.now = now
        batch = LibraryChangeBatch(seq: seq)
    }

    /// design §9.3: deleted entities leave a tombstone for incremental readers.
    func tombstone(_ db: Database, _ type: String, _ id: String) throws {
        try db.execute(sql: "INSERT INTO change_tombstone (seq, entity_type, entity_id) VALUES (?, ?, ?)", arguments: [seq, type, id])
    }

    /// What search reads of these tracks changed outside the track row:
    /// lyrics, or where the file is (§13.2).
    func searchTextChanged(_ db: Database, tracks ids: some Collection<String>) throws {
        guard !ids.isEmpty else { return }
        try db.execute(sql: "UPDATE track SET search_seq = ? WHERE id IN (SELECT value FROM json_each(?))",
                       arguments: [seq, EffectiveMetadata.jsonArray(Array(ids))])
    }

    mutating func trackUpdated(_ id: String, _ groups: Set<LibraryChangeBatch.FieldGroup>) {
        batch.tracksUpdated[id, default: []].formUnion(groups)
    }
}

extension LibraryStore {
    /// Runs one command (design §9.1, §9.3). The body sees the `seq` this
    /// transaction will commit as; it stamps `updated_seq` with it. A body
    /// that changed nothing leaves an empty batch: the transaction rolls
    /// back, `change_seq` stays, nothing is published and `nil` returns.
    /// `durable` commits with `synchronous = FULL` and `fullfsync` (§9.6):
    /// for commands that queue destructive file work.
    func perform(now: Int64 = LibraryStore.nowMs(), durable: Bool = false,
                 _ body: @escaping @Sendable (Database, inout CommandContext) throws -> Void) async throws -> LibraryChangeBatch? {
        let expected = LibraryRevision.expected
        let batch = try await pool.writeWithoutTransaction { db -> LibraryChangeBatch? in
            if durable { try db.execute(sql: "PRAGMA synchronous = FULL; PRAGMA fullfsync = ON") }
            defer { if durable { try? db.execute(sql: "PRAGMA synchronous = NORMAL; PRAGMA fullfsync = OFF") } }
            var result: LibraryChangeBatch?
            try db.inTransaction(.immediate) {
                let seq = (try Int64.fetchOne(db, sql: "SELECT change_seq FROM library") ?? 0) + 1
                var context = CommandContext(seq: seq, now: now)
                try LibraryRevision.check(db, expected)
                try body(db, &context)
                guard !context.batch.isEmpty else { return context.keepsRecords ? .commit : .rollback }
                // A row shows, and playback uses, every song of its recording.
                let touched = context.batch.media.union(context.batch.tracksUpdated.keys)
                context.batch.media.formUnion(try Self.otherVersions(db, of: touched).values.joined())
                // Membership counts as a change of the playlist.
                if !context.batch.playlistEntries.isEmpty {
                    try db.execute(sql: "UPDATE playlist SET updated_seq = ?, updated_at = ? WHERE id IN (SELECT value FROM json_each(?))",
                                   arguments: [seq, now, EffectiveMetadata.jsonArray(Array(context.batch.playlistEntries))])
                }
                try db.execute(sql: "UPDATE library SET change_seq = ?", arguments: [seq])
                result = context.batch
                return .commit
            }
            return result
        }
        if let batch { changes.publish(batch) }
        return batch
    }
}
