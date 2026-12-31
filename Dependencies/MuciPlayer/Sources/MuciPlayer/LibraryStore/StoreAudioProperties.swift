//
//  StoreAudioProperties.swift
//  kmgccc_player
//
//  Reads codec, bitrate and resolution of files that came into the library
//  without them, or were read by an earlier, less exact version, while the
//  app is idle (design §18).
//

import Foundation
import MuciAudio
import MuciBackgroundWork
import MuciLibraryStore

@MainActor
public final class StoreAudioProperties {
    public private(set) var source: StoreWorkSource!
    private let session: StoreLibrarySession
    private let playback: StorePlaybackStack
    /// What the listed items stand for.
    private var works: [String: AudioPropertiesWork] = [:]

    init(session: StoreLibrarySession, playback: StorePlaybackStack, libraryID: UUID, owner: BackgroundWorkOwner, scheduler: BackgroundWorkScheduler) {
        self.session = session
        self.playback = playback
        source = StoreWorkSource(.init(
            name: "audio-properties", domain: .audioProperties, resources: [.disk],
            load: { [weak self] in try await self?.backlog() ?? Backlog() },
            nextRetry: { time in try await session.read { try $0.nextJobRetry([.readAudioProperties], after: time) } },
            follows: { !$0.media.isEmpty || !$0.tracksInserted.isEmpty || !$0.tracksDeleted.isEmpty },
            unitSize: 16,
            work: { [weak self] ids, _, context in await self?.read(ids, context) ?? .cancelled }
        ), libraryID: libraryID, owner: owner, scheduler: scheduler)
    }

    func start() { source.start() }
    func close() { source.close() }

    private func backlog() async throws -> Backlog<String> {
        let backlog = try await session.read { store in
            try store.rereadAudioProperties(revision: ImportAudioFile.propertiesRevision)
            return try store.audioPropertiesBacklog(limit: 200)
        }
        works = Dictionary(backlog.items.map { ($0.target.id, $0) }) { first, _ in first }
        return Backlog(items: backlog.items.map(\.target.id), completed: backlog.completed, remaining: backlog.remaining, failed: backlog.failed)
    }

    /// The files of one unit are saved together, so lists refresh once.
    private func read(_ ids: [String], _ context: BackgroundWorkContext) async -> BackgroundWorkOutcome {
        let generation = session.jobGeneration
        var open: Set<String> = []
        var found: [(job: String, target: AnalysisTarget, audio: ImportedAudio)] = []
        var failure: String?
        do {
            for work in ids.compactMap({ works[$0] }) {
                try await context.checkpoint()
                guard let job = try await session.read({
                    try $0.claimJob(.readAudioProperties, for: work.target.job, generation: generation, payload: work.target.inputKey)
                }) else { continue }
                open.insert(job.id)
                guard let file = try await playback.openAudio(work.trackID, session: session) else {
                    // The file or its disk is away: worth another try.
                    let message = CocoaError(.fileReadNoSuchFile).localizedDescription
                    try await session.read { _ = try $0.failJob(job.id, generation: generation, error: message) }
                    open.remove(job.id)
                    failure = message
                    continue
                }
                let url = file.url, duration = file.duration
                let audio = await Task.detached(priority: context.taskPriority) {
                    ImportAudioFile.readAudioProperties(for: url, durationSeconds: duration).map(ImportedAudio.init)
                }.value
                file.lease.release()
                if let audio {
                    found.append((job.id, work.target, audio))
                } else {
                    let message = "undecodable"
                    try await session.read { _ = try $0.failJob(job.id, generation: generation, error: message, retryable: false) }
                    open.remove(job.id)
                    failure = message
                }
            }
            if !found.isEmpty {
                let read = found
                _ = try await session.write { try await $0.recordAudioProperties(read.map { ($0.target, $0.audio) }) }
                try await session.read { store in for item in read { try store.completeJob(item.job, generation: generation) } }
            }
            return found.isEmpty ? failure.map(BackgroundWorkOutcome.failed) ?? .completed : .completed
        } catch {
            let isStopped = Task.isCancelled || context.isCancelled || error is CancellationError || error is StoreLibrarySessionError
            let message = error.localizedDescription
            let jobs = open, session = self.session
            try? await Task {
                try await session.read { store in
                    for job in jobs {
                        if isStopped { try store.releaseJob(job, generation: generation) } else { try store.failJob(job, generation: generation, error: message) }
                    }
                }
            }.value
            return isStopped ? .cancelled : .failed(message)
        }
    }
}

nonisolated extension ImportedAudio {
    init(_ read: TrackAudioProperties) {
        self.init(format: read.format, codec: read.codec, bitrateKbps: read.bitrateKbps, sampleRate: read.sampleRateHz.map(Double.init),
                  bitDepth: read.bitDepth, channels: read.channelCount, decodedSampleRate: read.decodedSampleRateHz.map(Double.init),
                  isLossless: read.isLossless)
    }
}

nonisolated extension TrackAudioProperties {
    init(_ stored: ImportedAudio) {
        self.init(format: stored.format, codec: stored.codec, bitrateKbps: stored.bitrateKbps,
                  sampleRateHz: stored.sampleRate.map { Int($0.rounded()) }, bitDepth: stored.bitDepth, channelCount: stored.channels)
        decodedSampleRateHz = stored.decodedSampleRate.map { Int($0.rounded()) }
        isLossless = stored.isLossless
    }
}
