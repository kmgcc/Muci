//
//  NextSongLyricsPreloader.swift
//  myPlayer2
//
//  Reads the next song's lyrics ahead of the track change.
//

import Foundation
import MuciBackgroundWork
import MuciModels

/// Has the next queued song's content, lyrics included, read as upcoming
/// work of the App scheduler, so it is there when the song starts. Only the
/// library is read; nothing is searched online.
@MainActor
final class NextSongLyricsPreloader {
    private weak var scheduler: BackgroundWorkScheduler?
    private weak var contentSource: (any NowPlayingContentSource)?
    private var owner: BackgroundWorkOwner = .app
    private var handle: BackgroundTaskHandle?
    private var current: (track: UUID, next: UUID?)?

    init(contentSource: any NowPlayingContentSource) {
        self.contentSource = contentSource
    }

    func bind(scheduler: BackgroundWorkScheduler, owner: BackgroundWorkOwner) {
        self.scheduler = scheduler
        self.owner = owner
        reset()
    }

    /// Refresh the preload when playback advances or the queue selects a new successor.
    func update(
        activeSource: PlaybackSource,
        currentTrack: Track?,
        nextTrack: @autoclosure () -> Track?
    ) {
        guard activeSource == .local, let currentTrack, let scheduler else {
            reset()
            return
        }
        let next = nextTrack()
        guard current?.track != currentTrack.id || current?.next != next?.id else { return }
        current = (currentTrack.id, next?.id)
        handle?.cancel()
        handle = nil

        guard let next, next.id != currentTrack.id else { return }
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
