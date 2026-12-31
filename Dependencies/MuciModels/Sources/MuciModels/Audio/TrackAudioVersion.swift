//
//  TrackAudioVersion.swift
//  kmgccc_player
//
//  The files and server songs one recording can be played from, and which of
//  them comes first.
//

import Foundation
import MuciAudio
import PluginKit

public nonisolated struct TrackAudioVersion: Sendable, Equatable {
    /// The library's song this belongs to.
    public var trackID: UUID
    public var locator: TrackMediaLocator
    public var audioProperties: TrackAudioProperties?
    public var isAvailable = true
    /// Linked versions can differ slightly in length.
    public var duration: Double = 0

    public init(
        trackID: UUID,
        locator: TrackMediaLocator,
        audioProperties: TrackAudioProperties? = nil,
        isAvailable: Bool = true,
        duration: Double = 0
    ) {
        self.trackID = trackID
        self.locator = locator
        self.audioProperties = audioProperties
        self.isAvailable = isAvailable
        self.duration = duration
    }

    /// The part of the file that is played; nil for a whole file.
    public var mediaSelection: AudioMediaSelection? {
        locator.referencedFile?.primaryAudioProperties?.mediaSelection ?? audioProperties?.mediaSelection
    }
}

public nonisolated enum AudioVersionOrder {
    /// Best first. A file here comes before a server, unless the server's is
    /// known to be better; what is missing is tried last.
    public static func ordered(_ versions: [TrackAudioVersion], for track: UUID) -> [TrackAudioVersion] {
        guard versions.count > 1 else { return versions }
        var left = versions.sorted { a, b in
            if a.locator.isRemote != b.locator.isRemote { return !a.locator.isRemote }
            if (a.trackID == track) != (b.trackID == track) { return a.trackID == track }
            return a.trackID.uuidString < b.trackID.uuidString
        }
        let missing = left.filter { !$0.isAvailable }
        left.removeAll { !$0.isAvailable }
        var result: [TrackAudioVersion] = []
        while !left.isEmpty {
            let next = left.firstIndex { one in !left.contains { isBetter($0.audioProperties, than: one.audioProperties) } } ?? 0
            result.append(left.remove(at: next))
        }
        return result + missing
    }

    /// The library ranks original files. When a server will encode on demand,
    /// its original cannot outrank a playable file already here.
    public static func forPlayback(_ ranked: [TrackAudioVersion], isConverted: (TrackAudioVersion) -> Bool,
                            isHere: (RemoteTrackID) -> Bool, isAnswering: (SourceInstanceID) -> Bool) -> [TrackAudioVersion] {
        guard ranked.count > 1 else { return ranked }
        var first: [TrackAudioVersion] = [], converted: [TrackAudioVersion] = []
        var missing: [TrackAudioVersion] = [], away: [TrackAudioVersion] = []
        for version in ranked {
            if case .remote(let song) = version.locator {
                let answering = isAnswering(song.source)
                if (!answering || isConverted(version)) && !isHere(song) {
                    if !answering { away.append(version); continue }
                    if version.isAvailable { converted.append(version); continue }
                }
            }
            if version.isAvailable { first.append(version) } else { missing.append(version) }
        }
        return first + converted + missing + away
    }

    /// Only what the files themselves show; `false` when that is unclear.
    static func isBetter(_ a: TrackAudioProperties?, than b: TrackAudioProperties?) -> Bool {
        guard let a, let b, isLossy(b) else { return false }
        if isTrueLossless(a) { return true }
        // Bitrates only compare within one codec.
        guard isLossy(a), let codec = codec(a), codec == self.codec(b), a.sampleRateHz == b.sampleRateHz, a.channelCount == b.channelCount,
              let rate = a.bitrateKbps, let other = b.bitrateKbps, other > 0 else { return false }
        return Double(rate) >= Double(other) * 1.2
    }

    private static func codec(_ audio: TrackAudioProperties) -> String? { (audio.codec ?? audio.format)?.lowercased() }

    private static func isLossy(_ audio: TrackAudioProperties) -> Bool {
        audio.isLossless.map { !$0 } ?? ["mp3", "ogg", "opus", "aac"].contains(audio.format?.lowercased() ?? "")
    }

    /// Lossy audio stored again as lossless, or raised to a higher rate or
    /// depth, takes far less room than its numbers call for.
    private static func isTrueLossless(_ audio: TrackAudioProperties) -> Bool {
        guard audio.isLossless == true, let rate = audio.bitrateKbps, let sampleRate = audio.sampleRateHz, rate > 0, sampleRate > 0 else { return false }
        let pcm = Double(sampleRate) * Double(max(1, audio.bitDepth ?? 16)) * Double(max(1, audio.channelCount ?? 2)) / 1000
        return Double(rate) / pcm >= 0.3
    }
}
