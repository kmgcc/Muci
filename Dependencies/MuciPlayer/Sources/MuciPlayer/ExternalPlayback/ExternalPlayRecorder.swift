//
//  ExternalPlayRecorder.swift
//  kmgccc_player
//
//  Notes what was heard in other players while Muci shows them: one record
//  for each time a song plays, with the time that was really listened to.
//

import Foundation
import MuciLibraryStore
import MuciModels

@MainActor
final class ExternalPlayRecorder {
    private struct Play {
        var key: String
        var player: String
        var title: String
        var artist: String?
        var album: String?
        var attributes: [String: MusicMetadataValue] = [:]
        /// The song of the open library it was matched with.
        var trackID: UUID?
        var duration = 0.0
        var position: Double
        var listened = 0.0
        let startedAt: Date
        var endedAt: Date
    }

    /// How long a player may show no song, between two or after a hiccup,
    /// before the play is over.
    static let longestGap = 30.0

    private let write: @Sendable (ExternalPlay) async -> Void
    private let libraryID: String
    private let isOn: () -> Bool
    private let now: () -> Date
    /// Seconds that stand still while the Mac sleeps.
    private let uptime: () -> Double
    private var current: Play?
    private var isPlaying = false
    private var updatedAt: (date: Date, uptime: Double)?
    private var shownAt = 0.0
    private var tail: Task<Void, Never>?
    private var isClosed = false

    init(libraryID: String, isOn: @escaping () -> Bool = { AppSettings.shared.keepsExternalPlays },
         now: @escaping () -> Date = { Date() }, uptime: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
         write: @escaping @Sendable (ExternalPlay) async -> Void) {
        self.libraryID = libraryID
        self.isOn = isOn
        self.now = now
        self.uptime = uptime
        self.write = write
    }

    /// Called as often as the presentation is made anew. nil: Muci plays its
    /// own songs again.
    func update(_ song: NowPlayingPresentation?, player: @autoclosure () -> String?) {
        guard !isClosed else { return }
        let time = (date: now(), uptime: uptime())
        if isPlaying, let last = updatedAt {
            let passed = max(0, time.uptime - last.uptime)
            current?.listened += passed
            current?.endedAt = last.date.addingTimeInterval(passed)
        }
        updatedAt = time
        isPlaying = false

        guard let song else { return finish() }
        guard let key = song.externalStableKey, let title = song.externalRawTitle, !title.isEmpty else {
            if time.uptime - shownAt > Self.longestGap { finish() }
            return
        }
        shownAt = time.uptime
        if let current, current.key != key || Self.startsOver(current, at: song.currentTime) { finish() }
        if current == nil {
            guard song.isPlaying else { return }
            current = Play(key: key, player: player() ?? song.source.rawValue, title: title, position: song.currentTime,
                           startedAt: time.date, endedAt: time.date)
        }
        isPlaying = song.isPlaying
        current?.position = song.currentTime
        // These may arrive later than the title.
        if let artist = song.externalRawArtist, !artist.isEmpty { current?.artist = artist }
        if let album = song.externalRawAlbum, !album.isEmpty { current?.album = album }
        if song.duration > 0 { current?.duration = song.duration }
        if let attributes = song.externalMusicAttributes, !attributes.isEmpty { current?.attributes = attributes }
        // Without an answer yet, or again, the last one stands.
        if song.localTrack != nil || song.externalMatchConfidence != nil { current?.trackID = song.localTrack?.id }
    }

    /// From the end back to the beginning: the song is repeated.
    private static func startsOver(_ play: Play, at position: Double) -> Bool {
        play.duration > 0 && play.position > play.duration - 10 && play.position - position > play.duration / 2
    }

    /// The play is over as far as it is known; also called before quitting.
    func finish() {
        guard let play = current else { return }
        current = nil
        isPlaying = false
        // A song that was only touched, as in the library's own history.
        guard play.listened >= PlaybackSessionTracker.minPlayDuration, isOn() else { return }
        func ms(_ seconds: Double) -> Int64 { Int64((max(0, seconds) * 1000).rounded()) }
        var input = ExternalPlay(player: play.player, songKey: play.key, title: play.title, playedAt: StorePlaybackHistory.ms(play.startedAt))
        (input.artist, input.album) = (play.artist, play.album)
        input.match = play.trackID.map { ExternalPlay.Match(libraryID: libraryID, trackID: $0.uuidString) }
        input.durationMs = play.duration > 0 ? ms(play.duration) : nil
        if !play.attributes.isEmpty {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            input.attributes = (try? encoder.encode(play.attributes)).map { String(decoding: $0, as: UTF8.self) }
        }
        input.endedAt = StorePlaybackHistory.ms(play.endedAt)
        input.playedMs = ms(play.listened)
        input.endPositionMs = ms(play.position)
        input.utcOffsetSeconds = TimeZone.current.secondsFromGMT(for: play.startedAt)
        let previous = tail, write = write, record = input
        tail = Task {
            await previous?.value
            await write(record)
        }
    }

    /// Waits for what `finish` wrote.
    func drain() async { await tail?.value }

    func close() async {
        finish()
        isClosed = true
        await drain()
    }
}
