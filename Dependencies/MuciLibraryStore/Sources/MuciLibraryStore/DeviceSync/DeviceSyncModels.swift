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
    /// When the user let it begin; until then it is only connected.
    public var startedAt: Int64?
    public var comparedAt: Int64?
    public var syncedAt: Int64?

    public init(id: String = UUID().uuidString, kind: String, serverID: String, url: URL, deviceID: String, epoch: String,
                position: Int64 = 0, format: Int = DeviceSync.format, startedAt: Int64? = nil, comparedAt: Int64? = nil, syncedAt: Int64? = nil) {
        self.id = id
        self.kind = kind
        self.serverID = serverID
        self.url = url
        self.deviceID = deviceID
        self.epoch = epoch
        self.position = position
        self.format = format
        self.startedAt = startedAt
        self.comparedAt = comparedAt
        self.syncedAt = syncedAt
    }
}

/// One of several values in a record.
public enum DeviceSyncScalar: Codable, Sendable, Equatable {
    case int(Int64), real(Double), text(String)

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if let number = try? value.decode(Int64.self) { self = .int(number) }
        else if let number = try? value.decode(Double.self) { self = .real(number) }
        else { self = .text(try value.decode(String.self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .int(let number): try value.encode(number)
        case .real(let number): try value.encode(number)
        case .text(let text): try value.encode(text)
        }
    }

    /// A whole number may have been written as a real one.
    public static func == (a: Self, b: Self) -> Bool {
        switch (a, b) {
        case (.int(let a), .int(let b)): a == b
        case (.text(let a), .text(let b)): a == b
        case (.real(let a), .real(let b)): a == b
        case (.int(let a), .real(let b)), (.real(let b), .int(let a)): Double(a) == b
        default: false
        }
    }

    var real: Double? {
        switch self {
        case .int(let number): Double(number)
        case .real(let number): number
        case .text: nil
        }
    }

    var int: Int64? {
        switch self {
        case .int(let number): number
        case .real(let number): Int64(exactly: number)
        case .text: nil
        }
    }

    var text: String? { if case .text(let text) = self { text } else { nil } }
}

/// What a record says: one value, text or file, and where it came from. The
/// short names are the format shared by all devices and never change meaning.
public struct DeviceSyncValue: Codable, Sendable, Equatable {
    /// What a service takes as one value.
    static let sizeLimit = 4 * 1024 * 1024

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
    /// Values that only make sense together.
    public var fields: [String: DeviceSyncScalar]?
    /// An order, by the keys of what is in it.
    public var items: [String]?
    /// What else is known of it; no reason to send it again.
    public var info: [String: DeviceSyncScalar]?

    /// The same for the listener; where it came from may differ.
    func says(_ other: DeviceSyncValue) -> Bool {
        by == other.by && text == other.text && int == other.int && real == other.real && hash == other.hash && format == other.format
            && fields == other.fields && items == other.items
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

/// What a record belongs to, by what all devices know it by: the server's ID
/// of a song or playlist, the name of an artist or album, the ID a play was
/// given, or the list an order is for.
public struct DeviceSyncEntityKey: Hashable, Comparable, Sendable {
    public var type: String
    public var key: String

    public static func < (a: Self, b: Self) -> Bool { (a.type, a.key) < (b.type, b.key) }
}

public struct DeviceSyncKey: Hashable, Sendable {
    public var collection: String
    public var entity: DeviceSyncEntityKey
    public var slot: String

    /// What each collection is about.
    static let collections: [String: Set<String>] = [
        "metadata": ["track", "artist", "album"],
        "resource": ["track", "artist", "album", "playlist"],
        // Likes, plays, and what each device counted.
        "listening": ["track", "play"],
        "order": ["order", "album"],
        // Which songs the user said are one recording.
        "recording": ["track"],
        // Songs the user took out of the library.
        "removal": ["removed"],
        // What they are called elsewhere, by provider.
        "match": ["track", "artist", "album"],
        "motion": ["track", "album"],
        // Loudness, and where a music video starts.
        "analysis": ["track"],
    ]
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
        guard parts.count == 3, Self.collections[collection]?.contains(parts[0]) == true, !parts[1].isEmpty, !parts[2].isEmpty else { return nil }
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
    public enum Kind: Sendable { case lyrics, image, video }
    /// Larger ones stay on the device they are on.
    static let sizeLimit: Int64 = 1 << 30

    public var hash: String
    public var ext: String
    public var kind: Kind
    /// Of a video, as far as known.
    public var width: Int?
    public var height: Int?
    public var milliseconds: Int64?
    public var bytes: Int64?

    public static func == (a: Self, b: Self) -> Bool { a.hash == b.hash && a.kind == b.kind }
    public func hash(into hasher: inout Hasher) { hasher.combine(hash) }
}

/// What a round would move, before the first one.
public struct DeviceSyncOutlook: Sendable, Equatable {
    public var arriving = 0
    public var arrivingBytes: Int64 = 0
    public var leaving = 0
    public var leavingBytes: Int64 = 0

    public init() {}
}

/// A file to send.
public enum DeviceSyncContent: Sendable {
    case data(Data), file(URL)
}

/// What has news from the service.
public struct DeviceSyncArrivals: Sendable {
    public var entities: [DeviceSyncEntityKey] = []
    /// How many values there are to take in.
    var values = 0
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
    /// Names songs that are not here yet.
    var isOpen = false
    /// About what it takes to send.
    public var size: Int { key.key.utf8.count + (value?.json.utf8.count ?? 0) + 200 }
}

/// What became of a change.
public enum DeviceSyncOutcome: Sendable, Equatable {
    case stored(seq: Int64)
    /// The service's version, `nil` if it has none any more.
    case conflict(DeviceSyncRecord?)
    /// The server has its own.
    case unneeded
}

/// One song or other entity whose values differ from what was agreed on.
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
