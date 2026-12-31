//
//  PlaybackArtworkWarmer.swift
//  myPlayer2
//
//  Playback-window artwork preloading.
//

import AppKit
import Foundation
import MuciBackgroundWork
import MuciInterface
import MuciModels

/// Preloads the current track and a small neighbouring queue window.
///
/// The warmer owns only its cancellable warm-up handle and deduplication key;
/// playback state remains owned by `PlayerViewModel` and presentation remains
/// owned by `PlaybackCoordinator`. The warm-up runs as upcoming work of the
/// App background scheduler, so it never competes with idle preparation.
@MainActor
final class PlaybackArtworkWarmer {
    private let artworkCache: TrackArtworkCache
    private let motionArtworkCache: MotionArtworkFirstFrameCache?
    private weak var scheduler: BackgroundWorkScheduler?
    private var owner: BackgroundWorkOwner = .app
    private var handle: BackgroundTaskHandle?
    private var presentationSignature: String?
    /// Reads what the queued songs show.
    weak var contentSource: (any NowPlayingContentSource)?

    init(artworkCache: TrackArtworkCache, motionArtworkCache: MotionArtworkFirstFrameCache? = nil) {
        self.artworkCache = artworkCache
        self.motionArtworkCache = motionArtworkCache
    }

    /// Connects the warmer to the App scheduler. Until then nothing is warmed;
    /// the next presentation update after binding starts the warm-up.
    func bind(scheduler: BackgroundWorkScheduler, owner: BackgroundWorkOwner) {
        self.scheduler = scheduler
        self.owner = owner
        reset()
    }

    func update(
        activeSource: PlaybackSource,
        presentation: NowPlayingPresentation,
        queueRevision: Int = 0,
        currentQueueIndex: Int? = nil,
        queue: @autoclosure () -> [Track]
    ) {
        guard activeSource == .local, let currentTrack = presentation.localTrack else {
            reset()
            return
        }
        guard let scheduler else { return }
        let preparesMotion = presentation.isPlaying && AppSettings.shared.motionArtworkEnabled
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        // Progress-only presentation updates arrive several times per second.
        // Do not rebuild the queue window or resolve artwork paths unless the
        // current artwork input actually changed. The queue is intentionally an
        // autoclosure so its array copy is skipped on this hot no-op path.
        let nextPresentationSignature = [
            currentTrack.id.uuidString,
            presentation.artworkIdentity ?? "no-artwork-identity",
            presentation.artworkDisplayTrackID?.uuidString ?? "no-display-track",
            ArtworkDataFingerprint.sampledString(for: presentation.artworkData),
            presentation.isArtworkLoading ? "loading" : "ready",
            "queue:\(queueRevision):\(currentQueueIndex ?? -1):\(String(describing: presentation.localPlaybackOrderMode))",
            preparesMotion ? "motion" : "static",
        ].joined(separator: "|")
        guard nextPresentationSignature != presentationSignature else { return }
        presentationSignature = nextPresentationSignature

        let queue = queue()

        let currentIndex = currentQueueIndex.flatMap { index in
            queue.indices.contains(index) && queue[index].id == currentTrack.id ? index : nil
        } ?? queue.firstIndex(where: { $0.id == currentTrack.id })
        var targets: [Track] = [currentTrack]
        if let currentIndex {
            for offset in 1...2 {
                let index = currentIndex + offset
                if queue.indices.contains(index) {
                    targets.append(queue[index])
                }
            }
            let previousIndex = currentIndex - 1
            if queue.indices.contains(previousIndex) {
                targets.append(queue[previousIndex])
            }
        }

        var seen = Set<UUID>()
        targets.removeAll { !seen.insert($0.id).inserted }
        // The display queue is already in the shuffle session's actual order.
        // Decode only the immediate successor, and deduplicate shared square /
        // tall assets. No player or skin renderer is created by this work.
        let next = preparesMotion ? currentIndex.flatMap { queue.indices.contains($0 + 1) ? queue[$0 + 1].id : nil } : nil

        handle?.cancel()
        let currentID = currentTrack.id
        // The playing song may show a cover the library does not have.
        let fallback = presentation.artworkData.flatMap { data in
            data.isEmpty ? nil : TrackArtworkSource(trackID: currentID, artworkFileName: nil, artworkFileURL: nil, inlineArtworkData: data)
        }
        let artworkCache = artworkCache
        let motionArtworkCache = motionArtworkCache
        let warmed = targets
        handle = scheduler.submitWork(
            owner: owner,
            domain: .playbackArtwork,
            priority: .upcoming,
            resources: [.compute, .disk]
        ) { [weak self] context in
            guard let artwork = await self?.artwork(of: warmed) else { return }
            let covers = warmed.compactMap { track in
                track.id == currentID ? fallback ?? artwork[track.id]?.cover : artwork[track.id]?.cover
            }
            await artworkCache.warmPlaybackArtwork(
                for: Array(covers.prefix(1)),
                reason: "playback-current-window",
                context: context
            )
            if let motionArtworkCache, let next {
                var prepared: Set<MotionArtworkResource> = []
                for resource in artwork[next]?.motion ?? [] where prepared.insert(resource).inserted {
                    guard (try? await context.checkpoint()) != nil else { return }
                    await motionArtworkCache.prepare(resource, context: context)
                }
            }
            await artworkCache.warmPlaybackArtwork(
                for: Array(covers.dropFirst()), reason: "playback-current-window", context: context
            )
        }
    }

    private func artwork(of tracks: [Track]) async -> [UUID: QueuedTrackArtwork]? {
        await contentSource?.artwork(of: tracks)
    }

    func reset() {
        handle?.cancel()
        handle = nil
        presentationSignature = nil
    }
}
