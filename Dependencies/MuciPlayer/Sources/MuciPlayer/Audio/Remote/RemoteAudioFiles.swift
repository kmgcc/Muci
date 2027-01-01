//
//  RemoteAudioFiles.swift
//  kmgccc_player
//
//  The local files of songs from servers. A song that arrived whole while it
//  played stays in the cache, up to a limit; downloads are the library's own
//  files and only looked up here.
//

import CryptoKit
import Foundation
import MuciAudio
import MusicSources
import PluginKit

/// `@unchecked Sendable`: every `var` is guarded by `lock`.
public nonisolated final class RemoteAudioFiles: @unchecked Sendable {
    public static let shared = RemoteAudioFiles(folder: defaultFolder)
    static let defaultCacheLimit: Int64 = 1 << 30
    /// The disk is left this much, by the cache and by downloads.
    static let sparedDiskSpace: Int64 = 2 << 30

    private struct Live {
        let url: URL
        weak var source: (any AudioByteSource)?
    }

    private struct Cached {
        var bytes: Int64
        var usedAt: Date
    }

    private let lock = NSLock()
    private let folder: URL
    private var isPrepared = false
    private var live: [RemoteTrackID: Live] = [:]
    /// By file, `server/name`.
    private var cached: [String: Cached] = [:]
    private var limit = RemoteAudioFiles.defaultCacheLimit
    private var downloads: [RemoteTrackID: URL] = [:]
    private var keys: [RemoteTrackID: String] = [:]
    /// Told after songs came into the cache or left it.
    private var watchers: [UUID: @Sendable () -> Void] = [:]

    init(folder: URL) { self.folder = folder }

    private static var defaultFolder: URL {
        URL.cachesDirectory.appending(path: Bundle.main.bundleIdentifier ?? "kmgccc.player").appending(path: "RemoteAudio")
    }

    /// Songs open for playback; each is cached or removed when it closes.
    var arriving: URL { folder.appending(path: "Arriving") }
    private var cache: URL { folder.appending(path: "Songs") }

    /// Song IDs are the server's own words, so the file is named by a digest.
    /// With `lock` held.
    private func key(_ song: RemoteTrackID) -> String {
        if let key = keys[song] { return key }
        let key = Self.key(song)
        keys[song] = key
        return key
    }

    private static func key(_ song: RemoteTrackID) -> String {
        let digits = Array("0123456789abcdef".utf8)
        let name = SHA256.hash(data: Data(song.item.utf8)).flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }
        return song.source.rawValue + "/" + String(decoding: name, as: UTF8.self)
    }

    /// With `lock` held.
    private func prepare() {
        guard !isPrepared else { return }
        isPrepared = true
        let files = FileManager.default
        // What an earlier run left half done belongs to nobody.
        for item in (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where item.lastPathComponent != cache.lastPathComponent {
            try? files.removeItem(at: item)
        }
        try? files.createDirectory(at: arriving, withIntermediateDirectories: true)
        try? files.createDirectory(at: cache, withIntermediateDirectories: true)
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        for server in (try? files.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)) ?? [] {
            for file in (try? files.contentsOfDirectory(at: server, includingPropertiesForKeys: Array(keys))) ?? [] {
                guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true, let bytes = values.fileSize else { continue }
                cached[server.lastPathComponent + "/" + file.lastPathComponent] = Cached(bytes: Int64(bytes), usedAt: values.contentModificationDate ?? .distantPast)
            }
        }
    }

    /// Reads what the cache holds; the first use does it otherwise.
    func load() { lock.withLock { prepare() } }

    func newFile() throws -> URL {
        lock.withLock {
            prepare()
            return arriving.appending(path: UUID().uuidString)
        }
    }

    /// The song's file if all of it is here, also while it still plays.
    func complete(_ song: RemoteTrackID) -> URL? {
        lock.withLock {
            prepare()
            if let file = downloads[song], FileManager.default.isReadableFile(atPath: file.path) { return file }
            let key = self.key(song), file = cache.appending(path: key)
            if cached[key] != nil {
                if FileManager.default.isReadableFile(atPath: file.path) {
                    cached[key]?.usedAt = .now
                    // Remembers the order for the next launch.
                    try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: file.path)
                    return file
                }
                cached[key] = nil
            }
            guard let live = live[song], live.source?.isComplete == true else { return nil }
            return live.url
        }
    }

    /// A whole file other than a download.
    func cached(_ song: RemoteTrackID) -> URL? {
        lock.withLock {
            prepare()
            let key = self.key(song)
            if cached[key] != nil { return cache.appending(path: key) }
            guard let live = live[song], live.source?.isComplete == true else { return nil }
            return live.url
        }
    }

    /// Those of `songs` the cache holds. Asked for whole libraries, so off the
    /// main thread and without remembering their keys.
    func cachedSongs(among songs: () throws -> [RemoteTrackID]) rethrows -> Set<RemoteTrackID> {
        let held = lock.withLock {
            prepare()
            return Set(cached.keys)
        }
        return held.isEmpty ? [] : Set(try songs().filter { held.contains(Self.key($0)) })
    }

    func watch(_ id: UUID, _ change: (@Sendable () -> Void)?) { lock.withLock { watchers[id] = change } }

    /// With `lock` held.
    private func cacheChanged() { for change in watchers.values { change() } }

    /// Whether the song plays without its server.
    func isHere(_ song: RemoteTrackID) -> Bool {
        lock.withLock {
            prepare()
            return downloads[song] != nil || live[song]?.source?.isComplete == true || (!cached.isEmpty && cached[key(song)] != nil)
        }
    }

    func opened(_ song: RemoteTrackID, _ source: any AudioByteSource, at url: URL) {
        lock.withLock { live[song] = Live(url: url, source: source) }
    }

    /// Ends the use of a file: cached when it is whole, removed otherwise.
    /// Whoever still reads a removed file has it open, which is enough.
    func finished(_ song: RemoteTrackID, at url: URL, isComplete: Bool) {
        lock.withLock {
            prepare()
            if live[song]?.url == url { live[song] = nil }
            // A cached or downloaded one stays where it is.
            guard url.deletingLastPathComponent().lastPathComponent == arriving.lastPathComponent else { return }
            let key = self.key(song), file = cache.appending(path: key), files = FileManager.default
            guard isComplete, cached[key] == nil, downloads[song] == nil, let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else {
                try? files.removeItem(at: url)
                return
            }
            do {
                try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? files.removeItem(at: file)
                try files.moveItem(at: url, to: file)
                cached[key] = Cached(bytes: Int64(bytes), usedAt: .now)
                cacheChanged()
                trim()
            } catch { try? files.removeItem(at: url) }
        }
    }

    // MARK: The cache

    public var cacheBytes: Int64 {
        lock.withLock {
            prepare()
            return cached.values.reduce(0) { $0 + $1.bytes }
        }
    }

    public func setCacheLimit(_ bytes: Int64) {
        lock.withLock {
            limit = bytes
            guard isPrepared else { return }
            trim()
        }
    }

    public func clearCache() { lock.withLock { prepare(); drop(Array(cached.keys)) } }

    /// The server is gone from the library.
    func drop(server: SourceInstanceID) {
        lock.withLock {
            prepare()
            drop(cached.keys.filter { $0.hasPrefix(server.rawValue + "/") })
        }
    }

    /// Drops a cached file that is not the one the server lists now.
    func check(_ song: RemoteTrackID, listedBytes: Int64) {
        guard listedBytes > 0 else { return }
        lock.withLock {
            prepare()
            guard !cached.isEmpty else { return }
            let key = self.key(song)
            if let file = cached[key], file.bytes != listedBytes { drop([key]) }
        }
    }

    func drop(_ song: RemoteTrackID) { lock.withLock { prepare(); drop([key(song)]) } }

    private func drop(_ keys: [String]) {
        let held = keys.filter { cached.removeValue(forKey: $0) != nil }
        for key in held { try? FileManager.default.removeItem(at: cache.appending(path: key)) }
        if !held.isEmpty { cacheChanged() }
    }

    /// The song heard longest ago goes first. The last one stays, however long.
    private func trim() {
        var total = cached.values.reduce(0) { $0 + $1.bytes }
        var short = Self.freeSpace(at: cache).map { Self.sparedDiskSpace - $0 } ?? 0
        for (key, file) in cached.sorted(by: { $0.value.usedAt < $1.value.usedAt }).dropLast() {
            guard total > limit || short > 0 else { return }
            drop([key])
            total -= file.bytes
            short -= file.bytes
        }
    }

    /// `nil` when the disk does not say.
    static func freeSpace(at url: URL) -> Int64? {
        // A `URL` keeps the first answer it got.
        var url = url
        url.removeAllCachedResourceValues()
        // Not the space the system could clear: that may take a while.
        return (try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity.map(Int64.init)
    }

    // MARK: Downloads

    func setDownloads(_ files: [RemoteTrackID: URL]) { lock.withLock { downloads = files } }
}

/// A song that has arrived whole.
nonisolated final class StoredAudioBytes: AudioByteSource {
    struct Unreadable: Error {}
    private let handle: FileHandle
    private let size: Int64
    let isComplete = true
    var receivedBytes: Int64 { size }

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
    let isOriginal: Bool
    private let provider: BufferedPCMProvider
    private let files: RemoteAudioFiles

    init(song: RemoteTrackID, fileURL: URL, provider: BufferedPCMProvider, files: RemoteAudioFiles, isOriginal: Bool) {
        self.isOriginal = isOriginal
        self.song = song
        self.fileURL = fileURL
        self.provider = provider
        self.files = files
    }

    var isComplete: Bool { provider.isComplete }

    /// Seconds of the song that play without waiting. While the song is
    /// arriving this is what has been decoded: how many seconds the bytes
    /// behind it hold is not known for every format.
    var playable: ClosedRange<Double> {
        let frames = provider.playableFrames
        return Double(frames.lowerBound) / provider.sourceSampleRate...Double(frames.upperBound) / provider.sourceSampleRate
    }

    /// How long playback at `seconds` can go on; endless when the rest is here.
    func secondsAhead(of seconds: Double) -> Double {
        let playable = playable
        if playable.contains(seconds), playable.upperBound >= Double(provider.totalFrames) / provider.sourceSampleRate { return .infinity }
        return playable.contains(seconds) ? playable.upperBound - seconds : 0
    }

    /// Leaves the connection to more urgent downloads.
    func setPaused(_ paused: Bool) { provider.setPaused(paused) }

    func close() {
        let keep = isOriginal && isComplete
        provider.close()
        files.finished(song, at: fileURL, isComplete: keep)
    }
}

nonisolated extension AudioDecoderResource {
    /// Set for a song from a server.
    var remote: RemoteAudio? { companion as? RemoteAudio }
}
