//
//  AudioQuality.swift
//  kmgccc_player
//
//  The quality class of an audio file, for list badges and skins.
//

import Foundation
import MuciAudio

/// What a file's codec, resolution and bitrate amount to. It describes the
/// file, not its history: a lossless copy of a lossy file is lossless here.
public nonisolated struct AudioQuality: Equatable, Sendable {
    public nonisolated enum Tier: Equatable, Sendable {
        /// Lossless above 48 kHz or at 24 bits and more, DSD included.
        case hiRes
        case lossless
        /// Lossy, at a bitrate its codec is generally transparent at.
        case high
        case standard

        /// The badge.
        public var title: String {
            switch self {
            case .hiRes: "Hi-Res"
            case .lossless: "SQ"
            case .high: "HQ"
            case .standard: "LQ"
            }
        }

        public var name: String {
            switch self {
            case .hiRes: "高解析度无损"
            case .lossless: "无损"
            case .high: "高品质"
            case .standard: "标准品质"
            }
        }
    }

    /// One technical property as shown to the listener.
    public nonisolated struct Fact: Equatable, Sendable {
        public let title: String
        public let value: String
    }

    public let tier: Tier
    public let facts: [Fact]

    /// The class and every known property, one per line.
    public var detail: String { ([tier.name] + facts.map { "\($0.title)：\($0.value)" }).joined(separator: "\n") }

    /// `nil` while the codec, or a lossy file's bitrate, is unknown.
    public init?(_ properties: TrackAudioProperties) {
        guard let codec = properties.codec, !codec.isEmpty else { return nil }
        let name = Self.name(codec)
        if Self.isLossless(properties) {
            tier = (properties.sampleRateHz ?? 0) > 48_000 || (properties.bitDepth ?? 0) >= 24 || name == "DSD" ? .hiRes : .lossless
        } else {
            guard let bitrate = properties.bitrateKbps, bitrate > 0 else { return nil }
            tier = bitrate >= Self.highBitrate(name) ? .high : .standard
        }
        facts = Self.facts(properties)
    }

    /// What is known of the file; bit depth only where it means something.
    private static func facts(_ properties: TrackAudioProperties) -> [Fact] {
        var facts: [Fact] = []
        func add(_ title: String, _ value: String?) {
            if let value, !value.isEmpty { facts.append(Fact(title: title, value: value)) }
        }
        add("编码", properties.codec.map(name))
        add("文件格式", properties.format)
        if isLossless(properties), let depth = properties.bitDepth, depth > 0 { add("位深", "\(depth) bit") }
        if let rate = properties.sampleRateHz, rate > 0 { add("采样率", frequency(rate)) }
        if let bitrate = properties.bitrateKbps, bitrate > 0 { add("码率", "\(bitrate) kbps") }
        switch properties.channelCount ?? 0 {
        case ...0: break
        case 1: add("声道", "单声道")
        case 2: add("声道", "立体声")
        case let count: add("声道", "\(count) 声道")
        }
        return facts
    }

    /// Older records do not say it themselves; their codec does.
    public static func isLossless(_ properties: TrackAudioProperties) -> Bool {
        if let known = properties.isLossless { return known }
        let codec = (properties.codec ?? properties.format ?? "").lowercased()
        return ["alac", "flac", "pcm", "wav", "aif", "ape", "wv", "tta", "dsd", "dsf", "dff", "dst", "lossless"].contains { codec.contains($0) }
    }

    /// 320 kbps for MP3 and other older codecs; AAC, Vorbis and Opus get
    /// there with less. Stored bitrates are averages, so a little below counts.
    private static func highBitrate(_ name: String) -> Int {
        switch name {
        case "AAC", "M4A", "MP4", "Vorbis": 240
        case "Opus": 160
        default: 310
        }
    }

    /// Codec names as Core Audio and the codec library give them.
    private static func name(_ codec: String) -> String {
        let codec = codec.uppercased()
        if codec.hasPrefix("PCM") { return "PCM" }
        if codec.hasPrefix("DSD") || codec == "DST" { return "DSD" }
        if codec.hasPrefix("WMA") { return "WMA" }
        switch codec {
        case "WAVPACK": return "WavPack"
        case "VORBIS": return "Vorbis"
        case "OPUS": return "Opus"
        default: return codec
        }
    }

    private static func frequency(_ hertz: Int) -> String {
        let isMega = hertz >= 1_000_000
        let value = Double(hertz) / (isMega ? 1_000_000 : 1000)
        let number = value.formatted(.number.precision(.fractionLength(0...1)).grouping(.never).locale(Locale(identifier: "en_US")))
        return "\(number) \(isMega ? "MHz" : "kHz")"
    }
}
