//
//  RemoteLoudness.swift
//  kmgccc_player
//
//  Loudness of songs from servers. A song is measured once all of it has
//  arrived, or another device did it before.
//

import AVFoundation
import Foundation
import MuciAudio
import PluginKit

@MainActor
final class RemoteLoudness {
    nonisolated static let kind = "loudness.stream"
    /// Another method gives another result.
    nonisolated static let version = LoudnessMeasurement.currentAnalyzerVersion * 10_000 + LoudnessMeasurement.currentDecoderRuleVersion * 100
        + LoudnessMeasurement.currentTrimPolicyVersion

    private var measurements: [RemoteTrackID: LoudnessMeasurement] = [:]
    private var asked: Set<RemoteTrackID> = []
    private var reading: Set<RemoteTrackID> = []
    private var last: Task<Void, Never>?
    /// What the library keeps.
    var stored: ((RemoteTrackID) async -> LoudnessMeasurement?)?
    var store: ((RemoteTrackID, LoudnessMeasurement) -> Void)?
    var onMeasured: ((RemoteTrackID) -> Void)?

    func plan(_ song: RemoteTrackID, configuration: AudioLoudnessConfiguration) -> LoudnessPlaybackPlan {
        guard configuration.enabled else { return .disabled }
        let measurement = measurements[song]
        if measurement == nil, reading.insert(song).inserted {
            Task { [weak self] in
                _ = await self?.read(song)
                self?.reading.remove(song)
            }
        }
        return LoudnessPlaybackPlan(decision: LoudnessGainSelector.trackGain(configuration: configuration, measurement: measurement),
                                    albumKey: nil, awaitingAlbum: false, trackMeasured: measurement != nil)
    }

    private func read(_ song: RemoteTrackID) async -> Bool {
        guard measurements[song] == nil else { return true }
        guard let known = await stored?(song), known.isUsable else { return false }
        measurements[song] = known
        onMeasured?(song)
        return true
    }

    /// One song at a time, beside playback.
    func measure(_ song: RemoteTrackID, at file: URL) {
        guard asked.insert(song).inserted else { return }
        // Opened now: the file may be gone when its turn comes.
        guard let bytes = try? StoredAudioBytes(file) else { asked.remove(song); return }
        last = Task { [weak self, last] in
            await last?.value
            guard let isKnown = await self?.read(song), !isKnown else { return }
            let measured = await Task.detached(priority: .utility) { try? Self.measurement(of: bytes) }.value
            guard let self, let measured, measured.isUsable else { return }
            self.measurements[song] = measured
            self.store?(song, measured)
            self.onMeasured?(song)
        }
    }

    private nonisolated static func measurement(of bytes: StoredAudioBytes) throws -> LoudnessMeasurement {
        let decoder = try DecoderByteStream(bytes).openDecoder()
        let resource = try AudioDecoderResource(info: decoder.info, provider: decoder)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: resource.processingFormat, frameCapacity: 32_768),
              let channels = buffer.floatChannelData else { throw AudioDecodingError.invalidRange }
        let analyzer = LoudnessAnalyzer(format: decoder.sourceDSPFormat)
        while resource.framePosition < resource.length {
            try resource.read(into: buffer)
            guard buffer.frameLength > 0 else { break }
            analyzer.append(channelData: UnsafePointer(channels), frameCount: Int(buffer.frameLength))
        }
        guard Double(resource.framePosition) >= Double(resource.length) * LoudnessMeasurer.minimumDecodedShare else {
            throw AudioDecodingError.invalidRange
        }
        return analyzer.finish(playbackAACGaplessTrimEnabled: false)
    }
}
