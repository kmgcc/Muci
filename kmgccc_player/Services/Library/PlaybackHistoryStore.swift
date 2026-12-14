//
//  PlaybackHistoryStore.swift
//  myPlayer2
//
//  Main-actor access to the playback history of the open library. The
//  events live in its database, behind `PlaybackHistoryBackend`.
//

import Foundation
import Observation

nonisolated struct PlaybackHistoryItem: Identifiable, Equatable, Sendable {
    let id: UUID
    let trackID: UUID
    let playedAt: Date
    let title: String
    let artist: String
    let album: String
    let duration: Double
    let playedSeconds: Double
}

/// One finished play to append.
nonisolated struct PlaybackHistoryEntry: Sendable {
    let trackID: UUID
    let playedAt: Date
    let title: String
    let artist: String
    let album: String
    let duration: Double
    let playedSeconds: Double
}

/// Storage of history events. Reads are newest first.
@MainActor
protocol PlaybackHistoryBackend: AnyObject {
    /// Appends off the main thread; true once durable.
    func append(_ entry: PlaybackHistoryEntry) async -> Bool
    /// Appends and waits: the termination flush.
    func appendAndWait(_ entry: PlaybackHistoryEntry) -> Bool
    func waitForPendingWrites()
    func items(from start: Date?, to end: Date?, limit: Int?) -> [PlaybackHistoryItem]
    func count(before date: Date) -> Int
    func delete(_ ids: Set<UUID>) async -> Bool
    func deleteAll() async -> Bool
}

@Observable
@MainActor
final class PlaybackHistoryStore {
    @ObservationIgnored private let backend: PlaybackHistoryBackend
    @ObservationIgnored private var dailyCountsCache: [Date: Int]?
    private(set) var revision: Int = 0

    init(backend: PlaybackHistoryBackend) {
        self.backend = backend
    }

    /// Nothing is kept beyond the process; for previews and before a library opens.
    static func inMemory() -> PlaybackHistoryStore {
        PlaybackHistoryStore(backend: MemoryPlaybackHistory())
    }

    func record(track: Track, playedAt: Date, playedSeconds: Double) {
        record(trackID: track.id, playedAt: playedAt, title: track.title, artist: track.artist,
               album: track.album, duration: track.duration, playedSeconds: playedSeconds)
    }

    /// Synchronous path for termination flushes and tests. It waits behind
    /// any in-flight background write so ordering stays intact.
    func record(trackID: UUID, playedAt: Date, title: String, artist: String, album: String,
                duration: Double, playedSeconds: Double) {
        let entry = PlaybackHistoryEntry(trackID: trackID, playedAt: playedAt, title: title, artist: artist,
                                         album: album, duration: duration, playedSeconds: playedSeconds)
        guard backend.appendAndWait(entry) else { return }
        noteChanged()
    }

    /// Appends without blocking a track switch on I/O. Observers are
    /// notified on the main actor after the row is durable.
    func recordInBackground(trackID: UUID, playedAt: Date, title: String, artist: String, album: String,
                            duration: Double, playedSeconds: Double) async {
        let entry = PlaybackHistoryEntry(trackID: trackID, playedAt: playedAt, title: title, artist: artist,
                                         album: album, duration: duration, playedSeconds: playedSeconds)
        guard await backend.append(entry) else { return }
        noteChanged()
    }

    /// Blocks until queued background writes have reached the store.
    func waitForPendingWrites() {
        backend.waitForPendingWrites()
    }

    /// History changed, here or by another writer of the library.
    func noteChanged() {
        // A trim can remove records from the same day as the new event, so
        // invalidate rather than incrementing a potentially stale aggregate.
        dailyCountsCache = nil
        revision &+= 1
    }

    func fetchItems(limit: Int? = nil) -> [PlaybackHistoryItem] {
        backend.items(from: nil, to: nil, limit: limit)
    }

    func fetchItems(on date: Date) -> [PlaybackHistoryItem] {
        let start = Calendar.current.startOfDay(for: date)
        guard let end = Calendar.current.date(byAdding: .day, value: 1, to: start) else { return [] }
        return backend.items(from: start, to: end, limit: nil)
    }

    func fetchItems(from start: Date, to end: Date? = nil, limit: Int? = nil) -> [PlaybackHistoryItem] {
        backend.items(from: start, to: end, limit: limit)
    }

    func countItems(before date: Date) -> Int {
        backend.count(before: date)
    }

    @discardableResult
    func delete(itemID: UUID) async -> Bool {
        await delete(itemIDs: [itemID])
    }

    @discardableResult
    func delete(itemIDs: some Collection<UUID>) async -> Bool {
        let ids = Set(itemIDs)
        guard !ids.isEmpty else { return true }
        guard await backend.delete(ids) else { return false }
        noteChanged()
        return true
    }

    @discardableResult
    func clearAll() async -> Bool {
        guard await backend.deleteAll() else { return false }
        noteChanged()
        return true
    }

    func dailyPlayCounts() -> [Date: Int] {
        if let dailyCountsCache { return dailyCountsCache }
        var counts: [Date: Int] = [:]
        for item in fetchItems() {
            counts[Calendar.current.startOfDay(for: item.playedAt), default: 0] += 1
        }
        dailyCountsCache = counts
        return counts
    }
}

@MainActor
final class MemoryPlaybackHistory: PlaybackHistoryBackend {
    private var items: [PlaybackHistoryItem] = []

    func append(_ entry: PlaybackHistoryEntry) async -> Bool { appendAndWait(entry) }

    func appendAndWait(_ entry: PlaybackHistoryEntry) -> Bool {
        let item = PlaybackHistoryItem(id: UUID(), trackID: entry.trackID, playedAt: entry.playedAt, title: entry.title, artist: entry.artist,
                                       album: entry.album, duration: entry.duration, playedSeconds: entry.playedSeconds)
        items.insert(item, at: items.firstIndex { $0.playedAt <= entry.playedAt } ?? items.endIndex)
        return true
    }

    func waitForPendingWrites() {}

    func items(from start: Date?, to end: Date?, limit: Int?) -> [PlaybackHistoryItem] {
        let found = items.lazy.filter { item in
            start.map { item.playedAt >= $0 } ?? true && end.map { item.playedAt < $0 } ?? true
        }
        return limit.map { Array(found.prefix($0)) } ?? Array(found)
    }

    func count(before date: Date) -> Int { items.count { $0.playedAt < date } }

    func delete(_ ids: Set<UUID>) async -> Bool {
        items.removeAll { ids.contains($0.id) }
        return true
    }

    func deleteAll() async -> Bool {
        items.removeAll()
        return true
    }
}
