//
//  RemoteAudioFiles.swift
//  kmgccc_player
//
//  The local files of songs from servers. The last few that arrived whole
//  stay for the rest of the session, so playing one again downloads nothing.
//

import Foundation
import MusicSources
import PluginKit

/// `@unchecked Sendable`: every `var` is guarded by `lock`.
nonisolated final class RemoteAudioFiles: @unchecked Sendable {
    static let shared = RemoteAudioFiles(folder: defaultFolder)
    static let keptSongs = 5
    static let keptBytes: Int64 = 1 << 30

    private struct Live {
        let url: URL
        weak var source: (any AudioByteSource)?
    }

    private let lock = NSLock()
    private let folder: URL
    private var isPrepared = false
    private var live: [RemoteTrackID: Live] = [:]
    /// The most recently used last.
    private var kept: [(song: RemoteTrackID, url: URL, bytes: Int64)] = []

    init(folder: URL) { self.folder = folder }

    private static var defaultFolder: URL {
        URL.cachesDirectory.appending(path: Bundle.main.bundleIdentifier ?? "kmgccc.player").appending(path: "RemoteAudio")
    }

    func newFile() throws -> URL {
        try lock.withLock {
            if !isPrepared {
                // What an earlier run left behind belongs to nobody.
                try? FileManager.default.removeItem(at: folder)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                isPrepared = true
            }
            return folder.appending(path: UUID().uuidString)
        }
    }

    /// The song's file if all of it is here, also while it still plays.
    func complete(_ song: RemoteTrackID) -> URL? {
        lock.withLock {
            if let index = kept.firstIndex(where: { $0.song == song }) {
                kept.append(kept.remove(at: index))
                return kept.last?.url
            }
            guard let live = live[song], live.source?.isComplete == true else { return nil }
            return live.url
        }
    }

    func opened(_ song: RemoteTrackID, _ source: any AudioByteSource, at url: URL) {
        lock.withLock { live[song] = Live(url: url, source: source) }
    }

    /// Ends the use of a file: kept when it is whole, removed otherwise.
    /// Whoever still reads a removed file has it open, which is enough.
    func finished(_ song: RemoteTrackID, at url: URL, isComplete: Bool) {
        let removed: [URL] = lock.withLock {
            if live[song]?.url == url { live[song] = nil }
            if kept.contains(where: { $0.url == url }) { return [] }
            guard isComplete, !kept.contains(where: { $0.song == song }),
                  let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { return [url] }
            kept.append((song, url, Int64(bytes)))
            var removed: [URL] = []
            while kept.count > Self.keptSongs || (kept.count > 1 && kept.reduce(0) { $0 + $1.bytes } > Self.keptBytes) {
                removed.append(kept.removeFirst().url)
            }
            return removed
        }
        for url in removed { try? FileManager.default.removeItem(at: url) }
    }
}

/// A song that has arrived whole.
nonisolated final class StoredAudioBytes: AudioByteSource {
    struct Unreadable: Error {}
    private let handle: FileHandle
    private let size: Int64
    let isComplete = true

    init(_ url: URL) throws {
        handle = try FileHandle(forReadingFrom: url)
        size = Int64(try handle.seekToEnd())
    }

    func length() -> Int64 { size }
    func read(at offset: Int64, into buffer: UnsafeMutableRawPointer, count: Int) throws -> Int {
        let got = pread(handle.fileDescriptor, buffer, count, off_t(offset))
        guard got >= 0 else { throw Unreadable() }
        return got
    }
    func interruptReading() {}
    func resumeReading() {}
    func setPaused(_ paused: Bool) {}
    // The descriptor closes with the last reader.
    func close() {}
}

/// The audio of a song from a server while it is open.
nonisolated final class RemoteAudio: Sendable {
    let song: RemoteTrackID
    let fileURL: URL
    private let source: any AudioByteSource
    private let provider: BufferedPCMProvider
    private let files: RemoteAudioFiles

    init(song: RemoteTrackID, fileURL: URL, source: any AudioByteSource, provider: BufferedPCMProvider, files: RemoteAudioFiles) {
        self.song = song
        self.fileURL = fileURL
        self.source = source
        self.provider = provider
        self.files = files
    }

    var isComplete: Bool { source.isComplete }

    /// Seconds of the song that play without waiting. While the song is
    /// arriving this is what has been decoded: how many seconds the bytes
    /// behind it hold is not known for every format.
    var playable: ClosedRange<Double> {
        let frames = isComplete ? 0..<provider.totalFrames : provider.bufferedFrames
        return Double(frames.lowerBound) / provider.sourceSampleRate...Double(frames.upperBound) / provider.sourceSampleRate
    }

    /// How long playback at `seconds` can go on; endless when the rest is here.
    func secondsAhead(of seconds: Double) -> Double {
        let playable = playable
        if playable.contains(seconds), playable.upperBound >= Double(provider.totalFrames) / provider.sourceSampleRate { return .infinity }
        return playable.contains(seconds) ? playable.upperBound - seconds : 0
    }

    /// Leaves the connection to more urgent downloads.
    func setPaused(_ paused: Bool) { source.setPaused(paused) }

    func close() {
        let isComplete = isComplete
        provider.close()
        files.finished(song, at: fileURL, isComplete: isComplete)
    }
}
