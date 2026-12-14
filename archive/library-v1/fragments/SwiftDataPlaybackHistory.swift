//
//  PlaybackHistoryStore.swift
//  myPlayer2
//
//  Main-actor access to the playback history of the open library. The
//  events live in the v1 SwiftData store or in a v2 library's database;
//  `PlaybackHistoryBackend` hides which.
//

import Foundation
import Observation
import SwiftData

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
    /// A bounded event log keeps launch and day queries predictable even for
    /// libraries that have been played for years (v1 store).
    nonisolated static let maximumStoredRecords = 10_000

    @ObservationIgnored private let backend: PlaybackHistoryBackend
    @ObservationIgnored private var dailyCountsCache: [Date: Int]?
    private(set) var revision: Int = 0

    init(backend: PlaybackHistoryBackend) {
        self.backend = backend
    }

    /// A v1 library's SwiftData store.
    convenience init(context: LibraryContext) throws {
        self.init(backend: try SwiftDataPlaybackHistory(context: context))
    }

    static func inMemory() -> PlaybackHistoryStore {
        PlaybackHistoryStore(backend: SwiftDataPlaybackHistory.inMemory())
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
        NotificationCenter.default.post(name: .playbackHistoryDidChange, object: nil)
    }

    func fetchItems(limit: Int? = nil) -> [PlaybackHistoryItem] {
        backend.items(from: nil, to: nil, limit: limit)
    }

    func validateReadableStore(at expectedURL: URL) throws {
        guard let swiftData = backend as? SwiftDataPlaybackHistory else { return }
        try swiftData.validateReadableStore(at: expectedURL)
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

/// A v1 library's history: SwiftData next to the library (archived with the
/// v1 session).
@MainActor
final class SwiftDataPlaybackHistory: PlaybackHistoryBackend {
    private var modelContainer: ModelContainer
    private var modelContext: ModelContext
    private let writer: PlaybackHistoryWriter
    private var activeStoreURL: URL

    init(context: LibraryContext) throws {
        let container = try Self.makeContainer(context: context)
        self.modelContainer = container
        self.modelContext = ModelContext(container)
        self.writer = PlaybackHistoryWriter(container: container)
        self.activeStoreURL = context.paths.playbackHistoryStoreURL
    }

    private init(inMemoryContainer: ModelContainer) {
        self.modelContainer = inMemoryContainer
        self.modelContext = ModelContext(inMemoryContainer)
        self.writer = PlaybackHistoryWriter(container: inMemoryContainer)
        self.activeStoreURL = URL(fileURLWithPath: "/dev/null/kmgccc-playback-history")
    }

    static func inMemory() -> SwiftDataPlaybackHistory {
        SwiftDataPlaybackHistory(inMemoryContainer: makeInMemoryContainer())
    }

    func append(_ entry: PlaybackHistoryEntry) async -> Bool {
        await writer.write(entry)
    }

    func appendAndWait(_ entry: PlaybackHistoryEntry) -> Bool {
        writer.writeAndWait(entry)
    }

    func waitForPendingWrites() {
        writer.waitUntilIdle()
    }

    func validateReadableStore(at expectedURL: URL) throws {
        guard activeStoreURL.standardizedFileURL == expectedURL.standardizedFileURL else {
            throw LibraryStorageValidationError.historyStoreMismatch
        }
        _ = try modelContext.fetchCount(FetchDescriptor<PlaybackHistoryRecord>())
    }

    func items(from start: Date?, to end: Date?, limit: Int?) -> [PlaybackHistoryItem] {
        var descriptor: FetchDescriptor<PlaybackHistoryRecord>
        let order = [SortDescriptor(\PlaybackHistoryRecord.playedAt, order: .reverse)]
        switch (start, end) {
        case let (start?, end?):
            descriptor = FetchDescriptor(predicate: #Predicate { $0.playedAt >= start && $0.playedAt < end }, sortBy: order)
        case let (start?, nil):
            descriptor = FetchDescriptor(predicate: #Predicate { $0.playedAt >= start }, sortBy: order)
        case let (nil, end?):
            descriptor = FetchDescriptor(predicate: #Predicate { $0.playedAt < end }, sortBy: order)
        case (nil, nil):
            descriptor = FetchDescriptor(sortBy: order)
        }
        descriptor.fetchLimit = limit
        do {
            return try modelContext.fetch(descriptor).map(Self.makeItem)
        } catch {
            Log.warning("[PlaybackHistory] fetch failed: \(error)", category: .library)
            return []
        }
    }

    func count(before date: Date) -> Int {
        let descriptor = FetchDescriptor<PlaybackHistoryRecord>(predicate: #Predicate { $0.playedAt < date })
        do {
            return try modelContext.fetchCount(descriptor)
        } catch {
            Log.warning("[PlaybackHistory] count failed: \(error)", category: .library)
            return 0
        }
    }

    func delete(_ ids: Set<UUID>) async -> Bool {
        guard let allRecords = fetchAllRecordsForMutation() else { return false }
        let records = allRecords.filter { ids.contains($0.id) }
        guard !records.isEmpty else { return true }
        return save { records.forEach { modelContext.delete($0) } }
    }

    func deleteAll() async -> Bool {
        guard let records = fetchAllRecordsForMutation() else { return false }
        guard !records.isEmpty else { return true }
        return save { records.forEach { modelContext.delete($0) } }
    }

    private func save(_ change: () -> Void) -> Bool {
        change()
        do {
            try modelContext.save()
            return true
        } catch {
            modelContext.rollback()
            Log.error("[PlaybackHistory] delete failed: \(error)", category: .library)
            return false
        }
    }

    private func fetchAllRecordsForMutation() -> [PlaybackHistoryRecord]? {
        do {
            return try modelContext.fetch(FetchDescriptor<PlaybackHistoryRecord>())
        } catch {
            Log.error("[PlaybackHistory] mutation fetch failed: \(error)", category: .library)
            return nil
        }
    }

    private static func makeItem(_ record: PlaybackHistoryRecord) -> PlaybackHistoryItem {
        PlaybackHistoryItem(
            id: record.id,
            trackID: record.trackID,
            playedAt: record.playedAt,
            title: record.title,
            artist: record.artist,
            album: record.album,
            duration: record.duration,
            playedSeconds: record.playedSeconds
        )
    }

    private static func makeContainer(context: LibraryContext) throws -> ModelContainer {
        let schema = Schema([PlaybackHistoryRecord.self])
        let persistentStoreURL = PlaybackHistoryStorePaths.prepareStoreURL(in: context.paths)

        let initialAttempt = makePersistentContainer(schema: schema, storeURL: persistentStoreURL)
        if let container = initialAttempt.container {
            return container
        }

        if let error = initialAttempt.error,
           isConfirmedStoreCorruption(error),
           isolateDamagedStore(at: persistentStoreURL),
           let container = makePersistentContainer(schema: schema, storeURL: persistentStoreURL).container {
            Log.warning("[PlaybackHistory] recovered by rebuilding a damaged history store", category: .library)
            return container
        }

        Log.error("[PlaybackHistory] using an in-memory history store for this launch", category: .library)
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        // A second failure belongs to the library-open recovery flow. It must
        // not terminate the whole App before the recovery window can appear.
        return try ModelContainer(for: schema, configurations: [configuration])
    }

    private static func makeInMemoryContainer() -> ModelContainer {
        let schema = Schema([PlaybackHistoryRecord.self])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        return makeContainer(schema: schema, configuration: configuration)
    }

    private static func makeContainer(
        schema: Schema,
        configuration: ModelConfiguration
    ) -> ModelContainer {
        do {
            return try ModelContainer(for: schema, configurations: [configuration])
        } catch {
            fatalError("Could not create PlaybackHistory ModelContainer: \(error)")
        }
    }

    private static func makePersistentContainer(
        schema: Schema,
        storeURL: URL
    ) -> (container: ModelContainer?, error: Error?) {
        let configuration = ModelConfiguration(schema: schema, url: storeURL)
        do {
            return (try ModelContainer(for: schema, configurations: [configuration]), nil)
        } catch {
            Log.error("[PlaybackHistory] persistent store unavailable: \(error)", category: .library)
            return (nil, error)
        }
    }

    private static func isConfirmedStoreCorruption(_ error: Error) -> Bool {
        var pending = [error as NSError]
        var inspected = 0
        while let current = pending.popLast(), inspected < 16 {
            inspected += 1
            if current.domain == "NSSQLiteErrorDomain",
               [11, 24, 26].contains(current.code) {
                return true
            }

            let description = [
                current.localizedDescription,
                current.localizedFailureReason ?? ""
            ].joined(separator: " ").lowercased()
            if description.contains("database disk image is malformed")
                || description.contains("file is not a database")
                || description.contains("database corruption") {
                return true
            }

            if let underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError {
                pending.append(underlying)
            }
            if let detailed = current.userInfo["NSDetailedErrors"] as? [NSError] {
                pending.append(contentsOf: detailed)
            }
        }
        return false
    }

    @discardableResult
    private static func isolateDamagedStore(at storeURL: URL) -> Bool {
        let fileManager = FileManager.default
        let recoveryID = UUID().uuidString.lowercased()
        var movedStore = false
        var movedFiles: [(source: URL, isolated: URL)] = []

        for suffix in ["", "-wal", "-shm"] {
            let sourceURL = URL(fileURLWithPath: storeURL.path + suffix)
            guard fileManager.fileExists(atPath: sourceURL.path) else { continue }

            let isolatedURL = URL(fileURLWithPath: storeURL.path + ".corrupt-\(recoveryID)\(suffix)")
            do {
                try fileManager.moveItem(at: sourceURL, to: isolatedURL)
                movedStore = true
                movedFiles.append((sourceURL, isolatedURL))
            } catch {
                for movedFile in movedFiles.reversed() {
                    try? fileManager.moveItem(at: movedFile.isolated, to: movedFile.source)
                }
                Log.error(
                    "[PlaybackHistory] could not isolate \(sourceURL.lastPathComponent): \(error)",
                    category: .library
                )
                return false
            }
        }

        return movedStore
    }
}

/// Serial writer for new history events. It owns a second context on the
/// same container and touches it only on its queue, so inserts, trims and
/// saves stay off the main thread. Reads and user deletions keep using the
/// store's main-actor context, whose fetches go to the shared store.
private nonisolated final class PlaybackHistoryWriter: @unchecked Sendable {
    typealias Entry = PlaybackHistoryEntry

    /// Counting and trimming the oldest rows needs a sorted scan of the whole
    /// table. Checking on the first write and then every N writes keeps the
    /// log bounded (it may exceed the cap by at most N - 1 rows in between).
    private static let trimCheckInterval = 64

    private let container: ModelContainer
    private let queue = DispatchQueue(label: "kmgccc.playback-history.writer", qos: .utility)
    private var context: ModelContext?
    private var writesSinceTrimCheck = PlaybackHistoryWriter.trimCheckInterval

    init(container: ModelContainer) {
        self.container = container
    }

    func write(_ entry: Entry) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.perform(entry))
            }
        }
    }

    func writeAndWait(_ entry: Entry) -> Bool {
        queue.sync { perform(entry) }
    }

    func waitUntilIdle() {
        queue.sync {}
    }

    /// Runs only on `queue`.
    private func perform(_ entry: Entry) -> Bool {
        let context: ModelContext
        if let existing = self.context {
            context = existing
        } else {
            context = ModelContext(container)
            context.autosaveEnabled = false
            self.context = context
        }

        context.insert(PlaybackHistoryRecord(
            trackID: entry.trackID,
            playedAt: entry.playedAt,
            title: entry.title,
            artist: entry.artist,
            album: entry.album,
            duration: max(0, entry.duration),
            playedSeconds: max(0, entry.playedSeconds)
        ))

        do {
            writesSinceTrimCheck += 1
            if writesSinceTrimCheck >= Self.trimCheckInterval {
                writesSinceTrimCheck = 0
                try trimIfNeeded(in: context)
            }
            try context.save()
            return true
        } catch {
            context.rollback()
            Log.error("[PlaybackHistory] save failed: \(error)", category: .library)
            return false
        }
    }

    private func trimIfNeeded(in context: ModelContext) throws {
        let limit = PlaybackHistoryStore.maximumStoredRecords
        let count = try context.fetchCount(FetchDescriptor<PlaybackHistoryRecord>())
        guard count > limit else { return }

        var descriptor = FetchDescriptor<PlaybackHistoryRecord>(
            sortBy: [SortDescriptor(\PlaybackHistoryRecord.playedAt, order: .forward)]
        )
        descriptor.fetchLimit = count - limit
        for record in try context.fetch(descriptor) {
            context.delete(record)
        }
    }
}

extension Notification.Name {
    static let playbackHistoryDidChange = Notification.Name("playbackHistoryDidChange")
}
