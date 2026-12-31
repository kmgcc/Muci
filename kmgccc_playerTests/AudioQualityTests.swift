import AVFoundation
import XCTest
@testable import kmgccc_player
@testable import MuciAudio
@testable import MuciModels
@testable import MuciPlayer

final class AudioQualityTests: XCTestCase {
    private func quality(_ codec: String?, kbps: Int? = nil, rate: Int? = 44_100, depth: Int? = nil, lossless: Bool? = nil) -> AudioQuality? {
        var properties = TrackAudioProperties(format: "X", codec: codec, bitrateKbps: kbps, sampleRateHz: rate, bitDepth: depth)
        properties.isLossless = lossless
        return AudioQuality(properties)
    }

    func testLosslessClassesFollowResolution() {
        XCTAssertEqual(quality("FLAC", depth: 16, lossless: true)?.tier, .lossless)
        XCTAssertEqual(quality("ALAC", rate: 48_000, depth: 16)?.tier, .lossless)
        XCTAssertEqual(quality("FLAC", depth: 24)?.tier, .hiRes)
        XCTAssertEqual(quality("PCM_S16LE", rate: 96_000, depth: 16)?.tier, .hiRes)
        XCTAssertEqual(quality("DSD_LSBF_PLANAR", rate: 2_822_400, depth: 1, lossless: true)?.tier, .hiRes)
        // Lossy whatever its sample rate; hybrid WavPack says so itself.
        XCTAssertEqual(quality("MP3", kbps: 320, rate: 96_000)?.tier, .high)
        XCTAssertEqual(quality("WAVPACK", kbps: 400, depth: 24, lossless: false)?.tier, .high)
    }

    func testLossyClassesFollowBitrateOfTheCodec() {
        XCTAssertEqual(quality("MP3", kbps: 320)?.tier, .high)
        XCTAssertEqual(quality("MP3", kbps: 256)?.tier, .standard)
        XCTAssertEqual(quality("AAC", kbps: 256)?.tier, .high)
        XCTAssertEqual(quality("AAC", kbps: 128)?.tier, .standard)
        XCTAssertEqual(quality("OPUS", kbps: 160)?.tier, .high)
        XCTAssertEqual(quality("VORBIS", kbps: 192)?.tier, .standard)
    }

    func testUnreadFilesHaveNoClass() {
        XCTAssertNil(quality(nil, kbps: 320))
        XCTAssertNil(quality("MP3"))
    }

    func testBadgesAreShort() {
        XCTAssertEqual([AudioQuality.Tier.hiRes, .lossless, .high, .standard].map(\.title), ["Hi-Res", "SQ", "HQ", "LQ"])
    }

    func testDetailListsWhatIsKnown() {
        XCTAssertEqual(quality("FLAC", kbps: 2812, rate: 96_000, depth: 24)?.detail,
                       "高解析度无损\n编码：FLAC\n文件格式：X\n位深：24 bit\n采样率：96 kHz\n码率：2812 kbps")
        XCTAssertEqual(quality("DSD_LSBF_PLANAR", rate: 2_822_400, depth: 1)?.facts.map(\.value), ["DSD", "X", "1 bit", "2.8 MHz"])
        // A lossy stream has no bit depth of its own.
        XCTAssertEqual(quality("AAC", kbps: 256, depth: 32)?.facts.map(\.value), ["AAC", "X", "44.1 kHz", "256 kbps"])
    }

    /// Artwork and tags add to the file, not to the bitrate, and an ID3 tag
    /// before a FLAC does not hide its bit depth.
    func testPropertiesDescribeTheAudioAlone() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("tagged.flac")
        try writeFLAC(to: url)
        let plain = try XCTUnwrap(ImportAudioFile.readAudioProperties(for: url, durationSeconds: 1))
        XCTAssertEqual(plain.bitDepth, 16)

        // An ID3v2.3 tag of 128 KiB padding; its size is written in 7-bit bytes.
        var tagged = Data([0x49, 0x44, 0x33, 3, 0, 0, 0, 8, 0, 0])
        tagged.append(Data(count: 128 * 1024))
        tagged.append(try Data(contentsOf: url))
        try tagged.write(to: url)
        let read = try XCTUnwrap(ImportAudioFile.readAudioProperties(for: url, durationSeconds: 1))
        XCTAssertEqual(read.bitDepth, 16)
        XCTAssertEqual(read.bitrateKbps, plain.bitrateKbps)
    }

    /// Written from 16-bit samples: from floating point ones it would have 24
    /// bits, whatever the settings ask for.
    private func writeFLAC(to url: URL) throws {
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2, AVEncoderBitDepthHintKey: 16
        ], commonFormat: .pcmFormatInt16, interleaved: false)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 44_100))
        buffer.frameLength = 44_100
        for channel in 0..<2 {
            for frame in 0..<44_100 { buffer.int16ChannelData![channel][frame] = Int16.random(in: -16_000...16_000) }
        }
        try file.write(from: buffer)
    }
}
