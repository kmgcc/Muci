//
//  StoreMotionAlignment.swift
//  kmgccc_player
//
//  Finds where a song starts in its music video while the app is idle, and
//  answers the player from what is stored (design §18, D11).
//

import AVFoundation
import Foundation
import MuciBackgroundWork
import MuciFoundation
import MuciLibraryStore
import MuciModels
import PluginKit

@MainActor
public final class StoreMotionAlignment: MotionOffsetProviding {
    private struct Key: Hashable {
        var track: UUID
        var motion: String
    }

    private enum Known { case reading, offset(Double), none }

    public private(set) var source: StoreWorkSource!
    private let session: StoreLibrarySession
    private let playback: StorePlaybackStack
    private var known: [Key: Known] = [:]
    /// What the listed items stand for.
    private var works: [String: AlignmentWork] = [:]

    /// Server songs that were looked at, one after the other.
    private var arrived: Set<RemoteTrackID> = []
    private var aligning: Task<Void, Never>?

    private nonisolated static let version = 1

    init(session: StoreLibrarySession, playback: StorePlaybackStack, libraryID: UUID, owner: BackgroundWorkOwner, scheduler: BackgroundWorkScheduler) {
        self.session = session
        self.playback = playback
        source = StoreWorkSource(.init(
            name: "motion-alignment", domain: .motionAlignment, resources: [.compute, .disk],
            load: { [weak self] in try await self?.backlog() ?? Backlog() },
            nextRetry: { time in try await session.read { try $0.nextJobRetry([.alignMotion], after: time) } },
            follows: { !$0.resources.isEmpty || !$0.media.isEmpty || !$0.tracksDeleted.isEmpty || !$0.albums.isEmpty },
            work: { [weak self] ids, _, context in await self?.align(ids[0], context) ?? .cancelled }
        ), libraryID: libraryID, owner: owner, scheduler: scheduler)
    }

    func start() { source.start() }
    func close() {
        source.close()
        aligning?.cancel()
    }

    func apply(_ event: ChangeEvent) {
        source.apply(event)
        switch event {
        case .batch(let batch): if !batch.media.isEmpty { known = known.filter { !batch.media.contains($0.key.track.uuidString) } }
        case .overflow: known.removeAll()
        }
    }

    // MARK: Playback

    /// Views ask during their body update; the stored offset follows.
    public func offset(track: Track, video: URL) -> Double? {
        let key = Key(track: track.id, motion: video.deletingPathExtension().lastPathComponent)
        switch known[key] {
        case .offset(let offset): return offset
        case .reading?, Known.none?: return nil
        case nil: break
        }
        known[key] = .reading
        Task { [weak self, session] in
            let stored = try? await session.read { try $0.alignment(trackID: key.track.uuidString, motionHash: key.motion, currentVersion: Self.version) }
            guard let self, case .reading = self.known[key] else { return }
            if case .current(let record)? = stored, record.matched, let offset = record.offsetMs {
                self.known[key] = .offset(Double(offset) / 1000)
            } else {
                self.known[key] = Known.none
            }
        }
        return nil
    }

    // MARK: Backlog

    private func backlog() async throws -> Backlog<String> {
        let backlog = try await session.read { try $0.alignmentBacklog(currentVersion: Self.version, limit: 50) }
        works = Dictionary(backlog.items.map { ($0.job.id, $0) }) { first, _ in first }
        return Backlog(items: backlog.items.map(\.job.id), completed: backlog.completed, remaining: backlog.remaining, failed: backlog.failed)
    }

    private func align(_ id: String, _ context: BackgroundWorkContext) async -> BackgroundWorkOutcome {
        guard let work = works[id] else { return .completed }
        let generation = session.jobGeneration
        guard let job = try? await session.read({
            try $0.claimJob(.alignMotion, for: work.job, generation: generation, payload: work.target.inputKey)
        }) else { return .completed }
        do {
            guard let audio = try await playback.openAudio(work.trackID, session: session) else { throw CocoaError(.fileReadNoSuchFile) }
            defer { audio.lease.release() }
            let worker = Task.detached(priority: context.taskPriority) {
                try await Self.offset(of: audio.url, duration: audio.duration, in: work.motionURL) { try await context.checkpoint() }
            }
            let offset = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            try await keep(offset, for: work)
            try await session.read { try $0.completeJob(job.id, generation: generation) }
            return .completed
        } catch {
            let isStopped = Task.isCancelled || context.isCancelled || error is CancellationError || error is StoreLibrarySessionError
            let message = error.localizedDescription
            let session = self.session
            try? await Task {
                try await session.read { store in
                    if isStopped { try store.releaseJob(job.id, generation: generation) } else { try store.failJob(job.id, generation: generation, error: message) }
                }
            }.value
            return isStopped ? .cancelled : .failed(message)
        }
    }

    private func keep(_ offset: Double?, for work: AlignmentWork) async throws {
        try await session.read {
            _ = try $0.recordAlignment(work.target, motionHash: work.motionHash, algorithmVersion: Self.version,
                                       offsetMs: offset.map { Int64(($0 * 1000).rounded()) }, matched: offset != nil, confidence: nil)
        }
        if let track = UUID(uuidString: work.trackID) {
            known[Key(track: track, motion: work.motionHash)] = offset.map(Known.offset) ?? Known.none
        }
    }

    private nonisolated static func offset(of song: URL, duration: Double, in video: URL, checkpoint: @escaping @Sendable () async throws -> Void) async throws -> Double? {
        try await checkpoint()
        // A video without sound matches nothing.
        guard try await !AVURLAsset(url: video).loadTracks(withMediaType: .audio).isEmpty else { return nil }
        return try await MotionAudioAligner.alignment(song: song, video: video, songDuration: duration, checkpoint: checkpoint)
    }

    // MARK: Songs from servers

    /// All of a song is here for now: the time to find it in its video.
    func songArrived(_ song: RemoteTrackID, at file: URL) {
        guard arrived.insert(song).inserted else { return }
        aligning = Task { [weak self, session, aligning] in
            await aligning?.value
            guard !Task.isCancelled, let (works, seconds, type) = try? await session.read({ store -> ([AlignmentWork], Double, String)? in
                guard let target = try store.analysisTarget(server: song.source.rawValue, item: song.item),
                      let item = try store.playbackSnapshots([target.trackID]).value.first else { return nil }
                return (try store.alignmentBacklog(currentVersion: Self.version, limit: 4, track: target.trackID).items, Double(item.durationMs) / 1000, item.format ?? "")
            }), !works.isEmpty else { return }
            // Its own copy, under an ending that says what it is: the file may
            // be cleared away at any time. On the same volume it takes no space.
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent("Align-\(UUID().uuidString)").appendingPathExtension(type)
            guard (try? await offMain { try FileManager.default.copyItem(at: file, to: copy) }) != nil else {
                self?.arrived.remove(song)
                return
            }
            defer { try? FileManager.default.removeItem(at: copy) }
            for work in works {
                let worker = Task.detached(priority: .utility) {
                    try await Self.offset(of: copy, duration: seconds, in: work.motionURL) { try Task.checkCancellation() }
                }
                do {
                    let offset = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                    try await self?.keep(offset, for: work)
                } catch { Log.debug("[MotionAlignment] server song not aligned: \(error)", category: .library) }
            }
        }
    }
}
