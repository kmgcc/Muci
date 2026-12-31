//
//  StorePlaybackRecords.swift
//  kmgccc_player
//
//  What playback leaves behind in a library: track statistics and the
//  history timeline (design §9.4). Statistics are re-applied inside the
//  store's transaction to the stored value, so a concurrent writer never
//  loses a count; history rows are appended off the main thread.
//

import Foundation
import MuciFoundation
import MuciLibraryStore
import MuciModels

extension TrackPreferenceStats {
    public nonisolated init(_ stored: TrackStats) {
        func date(_ ms: Int64?) -> Date? { ms.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
        self.init()
        playCount = stored.playCount
        completePlayCount = stored.completePlayCount
        skipCount = stored.skipCount
        quickSkipCount = stored.quickSkipCount
        totalPlayedSeconds = Double(stored.totalPlayedMs) / 1000
        lastPlayedAt = date(stored.lastPlayedAt)
        lastCompletedAt = date(stored.lastCompletedAt)
        lastSkippedAt = date(stored.lastSkippedAt)
        manualLikeState = ManualLikeState(rawValue: stored.like.rawValue) ?? .none
    }

    /// Changes only what playback counts; the rest of `stats` is the store's.
    nonisolated func write(to stats: inout TrackStats) {
        func ms(_ date: Date?) -> Int64? { date.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) } }
        stats.playCount = playCount
        stats.completePlayCount = completePlayCount
        stats.skipCount = skipCount
        stats.quickSkipCount = quickSkipCount
        stats.totalPlayedMs = Int64((totalPlayedSeconds * 1000).rounded())
        stats.lastPlayedAt = ms(lastPlayedAt)
        stats.lastCompletedAt = ms(lastCompletedAt)
        stats.lastSkippedAt = ms(lastSkippedAt)
        stats.like = LikeState(rawValue: manualLikeState.rawValue) ?? .none
    }
}

extension ShuffleAffinity.Candidate {
    public nonisolated init(_ stored: ShuffleCandidate) {
        self.init(stats: TrackPreferenceStats(stored.stats), duration: Double(stored.durationMs) / 1000)
    }
}

/// Writes statistics changes in order. Each change runs again on the stored
/// value and the result is read back into the in-memory cache once no later
/// change of the same track is waiting.
@MainActor
public final class StoreStatsWriter {
    private let store: LibraryStore
    weak var cache: PreferenceStatsService?
    private var tail: Task<Void, Never>?
    private var waiting: [UUID: Int] = [:]

    init(store: LibraryStore) {
        self.store = store
    }

    func write(_ trackID: UUID, update: @escaping @Sendable (inout TrackPreferenceStats) -> Void) {
        let previous = tail
        let store = store
        waiting[trackID, default: 0] += 1
        tail = Task { [weak self] in
            await previous?.value
            let key = trackID.uuidString
            var stored: TrackStats?
            do {
                try await store.updateStats([key]) { _, stats in
                    var value = TrackPreferenceStats(stats)
                    update(&value)
                    value.write(to: &stats)
                }
                stored = try await store.reading { try $0.trackStats([key])[key] }
            } catch {
                Log.error("[StoreStats] write failed track=\(key): \(error)", category: .library)
            }
            self?.finish(trackID, stored: stored)
        }
    }

    /// Statistics changed by others: a like that came from a server.
    func changed(_ ids: Set<String>) {
        let held = ids.compactMap(UUID.init(uuidString:)).filter { waiting[$0] == nil && cache?.cachedStats(for: $0) != nil }
        guard !held.isEmpty else { return }
        let store = store
        Task {
            guard let stored = try? await store.reading({ try $0.trackStats(held.map(\.uuidString)) }) else { return }
            for id in held where waiting[id] == nil {
                if let stats = stored[id.uuidString] { cache?.replaceStats(for: id, with: TrackPreferenceStats(stats)) }
            }
        }
    }

    private func finish(_ trackID: UUID, stored: TrackStats?) {
        let left = (waiting[trackID] ?? 1) - 1
        waiting[trackID] = left > 0 ? left : nil
        guard left <= 0, let stored else { return }
        cache?.replaceStats(for: trackID, with: TrackPreferenceStats(stored))
    }

    /// Settings' "重置播放统计数据": every track's counts and preference go
    /// back to zero, likes stay. Runs after the queued writes; returns
    /// the number of tracks, nil when the store refused.
    public func resetAll() async -> Int? {
        let previous = tail
        let store = store
        let reset = Task { () -> [String: TrackStats]? in
            await previous?.value
            do {
                let ids = try await store.reading { try $0.trackIDs(scope: .all, sort: .title).value }
                _ = try await store.resetStats(ids, likes: false)
                return try await store.reading { try $0.trackStats(ids) }
            } catch {
                Log.error("[StoreStats] reset failed: \(error)", category: .library)
                return nil
            }
        }
        tail = Task { _ = await reset.value }
        guard let stored = await reset.value else { return nil }
        for (key, stats) in stored {
            guard let id = UUID(uuidString: key), waiting[id] == nil, cache?.cachedStats(for: id) != nil else { continue }
            cache?.replaceStats(for: id, with: TrackPreferenceStats(stats))
        }
        return stored.count
    }

    /// Waits for every queued write: before the session closes.
    public func drain() async {
        await tail?.value
    }
}

/// A library's history: `playback_event` rows. Removing a track keeps
/// its rows (the title, artist and album are a snapshot).
@MainActor
public final class StorePlaybackHistory: PlaybackHistoryBackend {
    private let store: LibraryStore
    /// Row IDs of the items handed out, for deletion by item ID.
    private var rowIDs: [UUID: Int64] = [:]
    /// In-flight background appends so session close waits for them before the store closes.
    private var inFlightAppends: [UUID: Task<Bool, Never>] = [:]

    init(store: LibraryStore) {
        self.store = store
    }

    public func append(_ entry: PlaybackHistoryEntry) async -> Bool {
        let token = UUID()
        let store = store
        let input = Self.input(entry)
        let task = Task<Bool, Never> {
            do {
                try await store.recordPlaybackEvent(input)
                return true
            } catch {
                Log.error("[StoreHistory] append failed: \(error)", category: .library)
                return false
            }
        }
        inFlightAppends[token] = task
        let succeeded = await task.value
        inFlightAppends[token] = nil
        return succeeded
    }

    /// Waits for every background append currently in flight before the store closes.
    func drain() async {
        while !inFlightAppends.isEmpty {
            let pending = inFlightAppends
            for (token, task) in pending {
                _ = await task.value
                inFlightAppends.removeValue(forKey: token)
            }
        }
    }

    /// The termination flush blocks the main thread on the store's writer,
    /// which never needs the main actor.
    public func appendAndWait(_ entry: PlaybackHistoryEntry) -> Bool {
        let store = store
        let input = Self.input(entry)
        let done = DispatchSemaphore(value: 0)
        let result = StoreWriteResult()
        Task.detached {
            do { try await store.recordPlaybackEvent(input); result.succeeded = true } catch {}
            done.signal()
        }
        guard done.wait(timeout: .now() + 2) == .success else { return false }
        return result.succeeded
    }

    /// Appends are awaited by their callers; nothing is queued here.
    public func waitForPendingWrites() {}

    public func items(from start: Date?, to end: Date?, limit: Int?) -> [PlaybackHistoryItem] {
        do {
            let events = try store.playbackHistory(from: start.map(Self.ms), to: end.map(Self.ms), limit: limit)
            return events.map { event in
                let item = Self.item(event)
                rowIDs[item.id] = event.id
                return item
            }
        } catch {
            Log.warning("[StoreHistory] fetch failed: \(error)", category: .library)
            return []
        }
    }

    public func count(before date: Date) -> Int {
        (try? store.playbackHistoryCount(before: Self.ms(date))) ?? 0
    }

    public func delete(_ ids: Set<UUID>) async -> Bool {
        let rows = ids.compactMap { rowIDs[$0] }
        guard !rows.isEmpty else { return true }
        do {
            try await store.deletePlaybackHistory(eventIDs: rows)
            ids.forEach { rowIDs[$0] = nil }
            return true
        } catch {
            Log.error("[StoreHistory] delete failed: \(error)", category: .library)
            return false
        }
    }

    public func deleteAll() async -> Bool {
        do {
            try await store.deletePlaybackHistory(before: Int64.max)
            rowIDs.removeAll()
            return true
        } catch {
            Log.error("[StoreHistory] clear failed: \(error)", category: .library)
            return false
        }
    }

    public nonisolated static func item(_ event: PlaybackEvent) -> PlaybackHistoryItem {
        PlaybackHistoryItem(
            id: event.eventUUID.flatMap(UUID.init(uuidString:)) ?? rowUUID(event.id), trackID: event.trackID.flatMap(UUID.init(uuidString:)) ?? removedTrack,
            playedAt: Date(timeIntervalSince1970: Double(event.playedAt) / 1000), title: event.title ?? "", artist: event.artist ?? "", album: event.album ?? "",
            duration: Double(event.durationMs ?? 0) / 1000, playedSeconds: Double(event.playedMs ?? 0) / 1000)
    }

    /// Rows of removed tracks point nowhere.
    private nonisolated static let removedTrack = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    /// Only rows written without an event UUID (none so far) need this.
    private nonisolated static func rowUUID(_ id: Int64) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-4000-8000-%012llx", id)) ?? removedTrack
    }

    public nonisolated static func ms(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    private static func input(_ entry: PlaybackHistoryEntry) -> PlaybackEventInput {
        PlaybackEventInput(
            trackID: entry.trackID.uuidString,
            playedAt: ms(entry.playedAt),
            playedMs: Int64((max(0, entry.playedSeconds) * 1000).rounded()),
            durationMs: Int64((max(0, entry.duration) * 1000).rounded()),
            outcome: entry.outcome,
            title: entry.title,
            artist: entry.artist,
            album: entry.album,
            details: entry.details
        )
    }
}

private nonisolated final class StoreWriteResult: @unchecked Sendable {
    var succeeded = false
}
