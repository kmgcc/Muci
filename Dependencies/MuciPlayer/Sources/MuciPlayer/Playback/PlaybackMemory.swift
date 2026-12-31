//
//  PlaybackMemory.swift
//  kmgccc_player
//
//  The song, position and queue of the last session, kept per library.
//

import Foundation
import MuciFoundation

public nonisolated struct PlaybackQueueSnapshot: Codable, Equatable, Sendable {
    enum Placement: String, Codable, Equatable, Sendable {
        case context
        case recommendation
        case manual
        case playNext
    }

    public struct Entry: Codable, Equatable, Sendable {
        public let trackID: UUID
        let placement: Placement
    }

    public let sourceTrackIDs: [UUID]
    public let entries: [Entry]
    let currentIndex: Int
    let isShuffle: Bool
    let temporaryMode: String?
    let removedTrackIDs: Set<UUID>
    let continuationSuppressed: Bool?
    /// Where the queue was started from, and whether shuffle stays in it.
    var queueSource: String? = nil
    var staysInCollection: Bool? = nil
    /// The listener did not edit the queue: it still is `queueSource`'s list.
    var followsSource: Bool? = nil
}

public nonisolated struct PlaybackMemory: Codable, Equatable, Sendable {
    public let savedAt: Date
    public let trackID: UUID
    public let currentTime: Double
    public let duration: Double
    public var queueTrackIDs: [UUID]?
    public var playbackOrderMode: String?
    /// Kept in its own file (`PlaybackQueueFile`): the position is saved every
    /// few seconds, the queue only when it changes. Memories written before
    /// that hold it here.
    public var queueSnapshot: PlaybackQueueSnapshot?

    public init(
        savedAt: Date,
        trackID: UUID,
        currentTime: Double,
        duration: Double,
        queueTrackIDs: [UUID]? = nil,
        playbackOrderMode: String? = nil,
        queueSnapshot: PlaybackQueueSnapshot? = nil
    ) {
        self.savedAt = savedAt
        self.trackID = trackID
        self.currentTime = currentTime
        self.duration = duration
        self.queueTrackIDs = queueTrackIDs
        self.playbackOrderMode = playbackOrderMode
        self.queueSnapshot = queueSnapshot
    }
}

/// The queue of the last session as a compact file beside the library's
/// derived data. A queue of the whole library takes about 33 bytes a song.
public nonisolated struct PlaybackQueueFile {
    private struct Contents: Codable {
        let source: Data
        let entries: Data
        let placements: Data
        let removed: Data
        let currentIndex: Int
        let isShuffle: Bool
        let temporaryMode: String?
        let continuationSuppressed: Bool?
        let queueSource: String?
        let staysInCollection: Bool?
        let followsSource: Bool?
    }

    private static let placements: [PlaybackQueueSnapshot.Placement] = [.context, .recommendation, .manual, .playNext]
    /// Keeps writes in order and lets quitting wait for the last one.
    private static let writer = DispatchQueue(label: "kmgccc.player.playback-queue", qos: .utility)

    public let url: URL

    public static func url(libraryID: UUID) -> URL {
        LibraryDerivedData.root(libraryID: libraryID.uuidString).appendingPathComponent("PlaybackQueue.plist")
    }

    /// `wait` is for closing and quitting, which must not leave it behind.
    public func save(_ snapshot: PlaybackQueueSnapshot?, wait: Bool) {
        let write: @Sendable () -> Void = { [url] in
            do {
                guard let snapshot else {
                    if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
                    return
                }
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Self.encode(snapshot).write(to: url, options: .atomic)
            } catch {
                Log.error("[PlaybackMemory] queue not saved: \(error)", category: .playback)
            }
        }
        if wait { Self.writer.sync(execute: write) } else { Self.writer.async(execute: write) }
    }

    func load() -> PlaybackQueueSnapshot? {
        Self.writer.sync { (try? Data(contentsOf: url)).flatMap(Self.decode) }
    }

    static func encode(_ snapshot: PlaybackQueueSnapshot) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(Contents(
            source: bytes(snapshot.sourceTrackIDs),
            entries: bytes(snapshot.entries.map(\.trackID)),
            placements: Data(snapshot.entries.map { UInt8(placements.firstIndex(of: $0.placement) ?? 0) }),
            removed: bytes(Array(snapshot.removedTrackIDs)),
            currentIndex: snapshot.currentIndex, isShuffle: snapshot.isShuffle,
            temporaryMode: snapshot.temporaryMode, continuationSuppressed: snapshot.continuationSuppressed,
            queueSource: snapshot.queueSource, staysInCollection: snapshot.staysInCollection, followsSource: snapshot.followsSource
        ))
    }

    static func decode(_ data: Data) -> PlaybackQueueSnapshot? {
        guard let contents = try? PropertyListDecoder().decode(Contents.self, from: data) else { return nil }
        let entries = ids(contents.entries), kinds = Array(contents.placements)
        guard entries.count == kinds.count, kinds.allSatisfy({ Int($0) < placements.count }) else { return nil }
        return PlaybackQueueSnapshot(
            sourceTrackIDs: ids(contents.source),
            entries: zip(entries, kinds).map { .init(trackID: $0, placement: placements[Int($1)]) },
            currentIndex: contents.currentIndex, isShuffle: contents.isShuffle, temporaryMode: contents.temporaryMode,
            removedTrackIDs: Set(ids(contents.removed)), continuationSuppressed: contents.continuationSuppressed,
            queueSource: contents.queueSource, staysInCollection: contents.staysInCollection, followsSource: contents.followsSource
        )
    }

    private static func bytes(_ ids: [UUID]) -> Data {
        ids.map(\.uuid).withUnsafeBytes { Data($0) }
    }

    private static func ids(_ data: Data) -> [UUID] {
        data.withUnsafeBytes { raw in
            stride(from: 0, to: raw.count - raw.count % 16, by: 16).map { UUID(uuid: raw.loadUnaligned(fromByteOffset: $0, as: uuid_t.self)) }
        }
    }
}

public nonisolated struct PlaybackMemoryStore {
    static let legacyKey = "playback.memory.v1"
    static let legacyOwnerKey = "playback.memory.v1.migratedLibraryID"
    static let keyPrefix = "playback.memory.v2"
    static let expirationInterval: TimeInterval = 18 * 60 * 60

    let defaults: UserDefaults
    let queueURL: @Sendable (UUID) -> URL

    public init(defaults: UserDefaults = .standard, queueURL: @escaping @Sendable (UUID) -> URL = PlaybackQueueFile.url(libraryID:)) {
        self.defaults = defaults
        self.queueURL = queueURL
    }

    public func queueFile(for libraryID: UUID) -> PlaybackQueueFile {
        PlaybackQueueFile(url: queueURL(libraryID))
    }

    func key(for libraryID: UUID) -> String {
        "\(Self.keyPrefix).\(libraryID.uuidString)"
    }

    /// Everything but the queue, which `queueFile(for:)` keeps.
    public func save(_ memory: PlaybackMemory, libraryID: UUID) {
        guard let data = try? JSONEncoder().encode(memory) else { return }
        defaults.set(data, forKey: key(for: libraryID))
    }

    public func loadValid(libraryID: UUID, now: Date = Date()) -> PlaybackMemory? {
        let scopedKey = key(for: libraryID)
        var data = defaults.data(forKey: scopedKey)
        if data == nil,
           defaults.string(forKey: Self.legacyOwnerKey) == nil,
           let legacyData = defaults.data(forKey: Self.legacyKey) {
            data = legacyData
            defaults.set(legacyData, forKey: scopedKey)
            defaults.set(libraryID.uuidString, forKey: Self.legacyOwnerKey)
            defaults.removeObject(forKey: Self.legacyKey)
        }

        guard let data,
              var memory = try? JSONDecoder().decode(PlaybackMemory.self, from: data) else {
            clear(libraryID: libraryID)
            return nil
        }
        guard now.timeIntervalSince(memory.savedAt) <= Self.expirationInterval else {
            clear(libraryID: libraryID)
            return nil
        }
        if memory.queueSnapshot == nil { memory.queueSnapshot = queueFile(for: libraryID).load() }
        return memory
    }

    public func clear(libraryID: UUID) {
        defaults.removeObject(forKey: key(for: libraryID))
        queueFile(for: libraryID).save(nil, wait: false)
    }

    public static func restorableTime(from memory: PlaybackMemory) -> Double {
        guard memory.currentTime.isFinite else { return 0 }
        let lowerBoundedTime = max(0, memory.currentTime)
        guard memory.duration.isFinite, memory.duration > 1 else { return lowerBoundedTime }
        return min(lowerBoundedTime, memory.duration - 1)
    }
}
