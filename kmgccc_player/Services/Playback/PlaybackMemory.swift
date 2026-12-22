//
//  PlaybackMemory.swift
//  kmgccc_player
//
//  The song, position and queue of the last session, kept per library.
//

import Foundation

nonisolated struct PlaybackQueueSnapshot: Codable, Equatable, Sendable {
    enum Placement: String, Codable, Equatable, Sendable {
        case context
        case recommendation
        case manual
        case playNext
    }

    struct Entry: Codable, Equatable, Sendable {
        let trackID: UUID
        let placement: Placement
    }

    let sourceTrackIDs: [UUID]
    let entries: [Entry]
    let currentIndex: Int
    let isShuffle: Bool
    let temporaryMode: String?
    let removedTrackIDs: Set<UUID>
    let continuationSuppressed: Bool?
}

nonisolated struct PlaybackMemory: Codable, Equatable, Sendable {
    let savedAt: Date
    let trackID: UUID
    let currentTime: Double
    let duration: Double
    var queueTrackIDs: [UUID]?
    var playbackOrderMode: String?
    var queueSnapshot: PlaybackQueueSnapshot?
}

nonisolated struct PlaybackMemoryStore {
    static let legacyKey = "playback.memory.v1"
    static let legacyOwnerKey = "playback.memory.v1.migratedLibraryID"
    static let keyPrefix = "playback.memory.v2"
    static let expirationInterval: TimeInterval = 18 * 60 * 60

    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    static func save(_ memory: PlaybackMemory, libraryID: UUID) {
        Self().save(memory, libraryID: libraryID)
    }

    static func loadValid(libraryID: UUID, now: Date = Date()) -> PlaybackMemory? {
        Self().loadValid(libraryID: libraryID, now: now)
    }

    static func clear(libraryID: UUID) {
        Self().clear(libraryID: libraryID)
    }

    func key(for libraryID: UUID) -> String {
        "\(Self.keyPrefix).\(libraryID.uuidString)"
    }

    func save(_ memory: PlaybackMemory, libraryID: UUID) {
        guard let data = try? JSONEncoder().encode(memory) else { return }
        defaults.set(data, forKey: key(for: libraryID))
    }

    func loadValid(libraryID: UUID, now: Date = Date()) -> PlaybackMemory? {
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
              let memory = try? JSONDecoder().decode(PlaybackMemory.self, from: data) else {
            clear(libraryID: libraryID)
            return nil
        }
        guard now.timeIntervalSince(memory.savedAt) <= Self.expirationInterval else {
            clear(libraryID: libraryID)
            return nil
        }
        return memory
    }

    func clear(libraryID: UUID) {
        defaults.removeObject(forKey: key(for: libraryID))
    }

    static func restorableTime(from memory: PlaybackMemory) -> Double {
        guard memory.currentTime.isFinite else { return 0 }
        let lowerBoundedTime = max(0, memory.currentTime)
        guard memory.duration.isFinite, memory.duration > 1 else { return lowerBoundedTime }
        return min(lowerBoundedTime, memory.duration - 1)
    }
}
