//
//  TrackAudioProperties.swift
//  kmgccc_player
//
//  Technical properties of an audio file.
//

import Foundation

/// Technical properties of the physical audio file at one location.
/// Different copies of the same recording may carry different encodes,
/// so these live per-location rather than on the track.
public nonisolated struct TrackAudioProperties: Codable, Equatable, Hashable, Sendable {
    public var format: String?
    /// Codec carried by the audio stream (for example AAC, ALAC, FLAC or
    /// PCM). `format` remains the container/filename format for compatibility.
    public var codec: String?
    public var bitrateKbps: Int?
    public var sampleRateHz: Int?
    public var bitDepth: Int?
    public var channelCount: Int?
    public var mediaSelection: AudioMediaSelection? = nil
    public var decodedSampleRateHz: Int? = nil
    public var isLossless: Bool? = nil

    public init(
        format: String? = nil,
        codec: String? = nil,
        bitrateKbps: Int? = nil,
        sampleRateHz: Int? = nil,
        bitDepth: Int? = nil,
        channelCount: Int? = nil
    ) {
        self.format = format
        self.codec = codec
        self.bitrateKbps = bitrateKbps
        self.sampleRateHz = sampleRateHz
        self.bitDepth = bitDepth
        self.channelCount = channelCount
    }
}
