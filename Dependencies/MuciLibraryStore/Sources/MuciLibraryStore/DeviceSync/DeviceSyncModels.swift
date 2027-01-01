import Foundation

/// A service that keeps a server's songs in step between devices. Its
/// sign-in is kept in the keychain, never here.
public struct DeviceSync: Sendable, Equatable, Identifiable {
    /// The kinds of data this version reads. Raised when one is added, so
    /// that what was passed over is read once more.
    public static let format = 1

    public var id: String
    public var kind: String
    public var serverID: String
    public var url: URL
    public var deviceID: String
    public var epoch: String
    public var position: Int64
    public var format: Int
    public var comparedAt: Int64?
    public var syncedAt: Int64?

    public init(id: String = UUID().uuidString, kind: String, serverID: String, url: URL, deviceID: String, epoch: String,
                position: Int64 = 0, format: Int = DeviceSync.format, comparedAt: Int64? = nil, syncedAt: Int64? = nil) {
        self.id = id
        self.kind = kind
        self.serverID = serverID
        self.url = url
        self.deviceID = deviceID
        self.epoch = epoch
        self.position = position
        self.format = format
        self.comparedAt = comparedAt
        self.syncedAt = syncedAt
    }
}

/// What a record says: one value, text or file, and where it came from. The
/// short names are the format shared by all devices and never change meaning.
public struct DeviceSyncValue: Codable, Sendable, Equatable {
    /// What a service takes as one value.
    static let sizeLimit = 256 * 1024

    public enum Choice: String, Codable, Sendable { case user, auto }

    public var by: Choice
    public var origin: String
    public var provider: String?
    public var item: String?
    public var url: String?
    public var confidence: Double?
    public var match: String?
    /// The value, by its kind; none of them: the user left it empty.
    public var text: String?
    public var int: Int64?
    public var real: Double?
    /// A file by its content; none: the user wants no lyrics or cover here.
    public var hash: String?
    public var format: String?
    public var ext: String?

    /// The same for the listener; where it came from may differ.
    func says(_ other: DeviceSyncValue) -> Bool {
        by == other.by && text == other.text && int == other.int && real == other.real && hash == other.hash && format == other.format
    }

    init?(json: String?) {
        guard let json, let value = try? JSONDecoder().decode(Self.self, from: Data(json.utf8)) else { return nil }
        self = value
    }

    init(by: Choice, origin: String) {
        self.by = by
        self.origin = origin
    }

    /// Always in the same order: equal values are equal text.
    var json: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}

/// A song, artist or album by what all devices know it by: the server's ID
/// of the song, or the name.
public struct DeviceSyncEntityKey: Hashable, Comparable, Sendable {
    public var type: String
    public var key: String

    public static func < (a: Self, b: Self) -> Bool { (a.type, a.key) < (b.type, b.key) }
}

public struct DeviceSyncKey: Hashable, Sendable {
    public var collection: String
    public var entity: DeviceSyncEntityKey
    public var slot: String

    static let collections: Set<String> = ["metadata", "resource"]
    static let types: Set<String> = ["track", "artist", "album"]
    /// What a service takes as a key.
    static let keyLimit = 512

    /// "track/title/<the song's ID>"; the ID comes last, as it may hold a slash.
    public var key: String { "\(entity.type)/\(slot)/\(entity.key)" }

    init(_ collection: String, _ entity: DeviceSyncEntityKey, _ slot: String) {
        self.collection = collection
        self.entity = entity
        self.slot = slot
    }

    /// `nil`: a kind of data this version does not know.
    public init?(collection: String, key: String) {
        let parts = key.split(separator: "/", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard Self.collections.contains(collection), parts.count == 3, Self.types.contains(parts[0]), !parts[1].isEmpty, !parts[2].isEmpty else { return nil }
        self.init(collection, DeviceSyncEntityKey(type: parts[0], key: parts[2]), parts[1])
    }
}

/// A record as the service has it.
public struct DeviceSyncRecord: Sendable, Equatable {
    public var key: DeviceSyncKey
    /// `nil`: deleted.
    public var value: DeviceSyncValue?
    public var modifiedAt: Int64
    public var seq: Int64

    public init(key: DeviceSyncKey, value: DeviceSyncValue?, modifiedAt: Int64, seq: Int64) {
        self.key = key
        self.value = value
        self.modifiedAt = modifiedAt
        self.seq = seq
    }
}

/// A file a record waits for.
public struct DeviceSyncFile: Hashable, Sendable {
    public var hash: String
    public var ext: String
    public var isLyrics: Bool
}

/// Songs, artists and albums with news from the service.
public struct DeviceSyncArrivals: Sendable {
    public var entities: [DeviceSyncEntityKey] = []
    public var files: [DeviceSyncFile] = []
    /// Where the next page starts; `nil`: this was the last.
    public var next: DeviceSyncEntityKey?
}

/// A change for the service.
public struct DeviceSyncChange: Sendable, Equatable {
    /// Something found online is only sent if the server lacks it.
    public enum Question: Sendable, Hashable { case lyrics(item: String), artwork(id: String) }

    public var key: DeviceSyncKey
    public var value: DeviceSyncValue?
    public var modifiedAt: Int64
    /// The version it follows on.
    public var base: Int64
    public var question: Question?
}

/// What became of a change.
public enum DeviceSyncOutcome: Sendable, Equatable {
    case stored(seq: Int64)
    /// The service's version, `nil` if it has none any more.
    case conflict(DeviceSyncRecord?)
    /// The server has its own.
    case unneeded
}

/// One song, artist or album whose values differ from what was agreed on.
public struct DeviceSyncDeparture: Sendable {
    public var type: String
    public var id: String
    var stamp: Int64
    public var changes: [DeviceSyncChange]
}

public struct DeviceSyncDepartures: Sendable {
    public var entities: [DeviceSyncDeparture] = []
    public var next: DeviceSyncEntityKey?
}
