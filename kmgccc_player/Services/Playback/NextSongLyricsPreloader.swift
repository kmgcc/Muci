//
//  NextSongLyricsPreloader.swift
//  myPlayer2
//
//  Reads the next song's lyrics ahead of the track change.
//

import Foundation

/// Has the next queued song's content, lyrics included, read as upcoming
/// work of the App scheduler, so it is there when the song starts. Only the
/// library is read; nothing is searched online.
@MainActor
final class NextSongLyricsPreloader {
    private weak var scheduler: BackgroundWorkScheduler?
    private weak var contentSource: (any NowPlayingContentSource)?
    private var owner: BackgroundWorkOwner = .app
    private var handle: BackgroundTaskHandle?
    private var current: (track: UUID, queueRevision: Int)?

    init(contentSource: any NowPlayingContentSource) {
        self.contentSource = contentSource
    }

    func bind(scheduler: BackgroundWorkScheduler, owner: BackgroundWorkOwner) {
        self.scheduler = scheduler
        self.owner = owner
        reset()
    }

    /// Called with each presentation update; work happens only when the
    /// current song or the queue changed.
    func update(
        activeSource: PlaybackSource,
        currentTrack: Track?,
        queueRevision: Int,
        queue: @autoclosure () -> [Track]
    ) {
        guard activeSource == .local, let currentTrack, let scheduler else {
            reset()
            return
        }
        guard current?.track != currentTrack.id || current?.queueRevision != queueRevision else { return }
        current = (currentTrack.id, queueRevision)
        handle?.cancel()
        handle = nil

        let queue = queue()
        guard let index = queue.firstIndex(where: { $0.id == currentTrack.id }),
              queue.indices.contains(index + 1) else { return }
        let next = queue[index + 1]
        guard next.id != currentTrack.id else { return }
        handle = scheduler.submitWork(
            owner: owner,
            domain: .nextSongLyrics,
            priority: .upcoming,
            resources: [.disk]
        ) { [weak self] context in
            guard (try? await context.checkpoint()) != nil else { return }
            await self?.preload(next)
        }
    }

    private func preload(_ track: Track) async {
        await contentSource?.preload(track)
    }

    func reset() {
        handle?.cancel()
        handle = nil
        current = nil
    }
}
