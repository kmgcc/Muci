import AVFoundation
import CryptoKit
import XCTest
@testable import kmgccc_player
@testable import MuciAudio

/// Renders fixed input through the App's own audio code and writes what comes
/// out, so that two versions of the App can be compared sample by sample.
/// Runs only with `BASELINE_OUTPUT` set; see `Tools/AudioBaseline`.
final class AudioBaselineTests: XCTestCase {
    private struct Effect {
        let name: String
        let configuration: AudioDSPConfiguration
        var context = DSPEqualLoudnessContext.inactive
    }

    private struct Entry: Codable {
        let name: String
        let frames: Int
        let channels: Int
        let sampleRate: Double
        let latency: Int
        let sha256: String
        let meters: String
        let diagnostics: [String]
    }

    private struct Timing: Codable {
        let name: String
        let round: Int
        let blocks: Int
        let meanMicroseconds: Double
        let medianMicroseconds: Double
        let p99Microseconds: Double
        let maxMicroseconds: Double
        /// Per block. The clock rate changes with load, so time alone cannot
        /// tell a few percent apart; these can.
        let cycles: Double
        let instructions: Double
    }

    /// The renderer's 2048, with other sizes between. Fixed, because hybrid
    /// bass gives other samples for other block sizes (DEBT-4).
    private static let blocks = [2048, 2048, 512, 2048, 4096, 1024, 2048, 1536]

    private var output: URL!
    private var input: URL?

    override func setUpWithError() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["BASELINE_OUTPUT"] else { throw XCTSkip("BASELINE_OUTPUT is not set") }
        output = URL(fileURLWithPath: path, isDirectory: true)
        input = environment["BASELINE_INPUT"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    }

    // MARK: - Output

    func testRenderEffects() throws {
        var entries: [Entry] = []
        for rate in [44_100.0, 48_000, 96_000] {
            for channels in [1, 2] {
                let signal = Self.signal(rate: rate, channels: channels)
                for effect in Self.effects() {
                    entries.append(try render(effect, signal, name: "\(effect.name)-\(Int(rate))-\(channels)ch"))
                }
            }
        }
        for (name, music) in try musicFiles() {
            for effect in Self.effects() { entries.append(try render(effect, music, name: "\(effect.name)-\(name)")) }
        }
        try write(entries, to: "effects.json")
        // Mono has no front pair, so the stereo effects step aside there.
        let skipped = entries.filter { !$0.diagnostics.isEmpty && !($0.channels == 1 && Set($0.diagnostics) == ["frontStereoPairUnavailable"]) }
        XCTAssertEqual(skipped.map(\.name), [])
        for entry in entries where entry.channels == 2 && !entry.name.hasPrefix("off-") && !entry.name.hasPrefix("empty-") {
            let plain = entries.first { $0.name.hasPrefix("off-") && entry.name.hasSuffix($0.name.dropFirst(3)) }
            XCTAssertNotEqual(entry.sha256, plain?.sha256, "\(entry.name) left the audio as it was")
        }
    }

    /// Settings change while it plays, the chain starts over, and playback
    /// jumps, each at a fixed block.
    func testRenderChangesWhilePlaying() throws {
        let signal = Self.signal(rate: 48_000, channels: 2)
        var entries: [Entry] = []
        for effect in Self.effects() where effect.configuration.enabled {
            var changed = effect.configuration
            changed.inputTrimDB = -3
            changed.nodes.insert(.parametricEQ(nodeID: Self.id(90), bands: Self.bands(gain: -4)), at: 0)
            let format = Self.format(signal)
            var processor = AudioDSPProcessor(configuration: effect.configuration, format: format, context: effect.context)
            let latency = processor.processingLatencyFrames
            var rendered: [Float] = []
            var position = 0, block = 0
            while position < signal.frames {
                switch block {
                case 20, 60:
                    let next = AudioDSPProcessor(configuration: block == 20 ? changed : effect.configuration, format: format, context: effect.context)
                    next.inheritState(from: processor)
                    processor = next
                case 40:
                    processor.reset()
                case 80:
                    position += 24_000
                    processor.reset()
                    processor.warm(with: [signal.slice(frameOffset: position - 8192, frameCount: 8192)])
                default: break
                }
                let count = min(Self.blocks[block % Self.blocks.count], signal.frames - position)
                rendered += process(signal, at: position, count, by: processor).data
                position += count
                block += 1
            }
            entries.append(try keep(rendered, name: "changes-\(effect.name)", like: signal, latency: latency, processor: processor, meters: ""))
        }
        try write(entries, to: "changes.json")
    }

    func testMeasureLoudness() throws {
        struct Loudness: Codable {
            let name: String
            let measurement: LoudnessMeasurement
        }
        var results: [Loudness] = []
        var signals = [44_100.0, 48_000, 96_000].flatMap { rate in
            [1, 2].map { ("\(Int(rate))-\($0)ch", Self.signal(rate: rate, channels: $0)) }
        }
        signals += try musicFiles()
        for (name, pcm) in signals {
            let analyzer = LoudnessAnalyzer(format: Self.format(pcm))
            var channels = (0..<pcm.channelCount).map { channel in
                (0..<pcm.frames).map { pcm.data[$0 * pcm.channelCount + channel] }
            }
            let pointers = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: channels.count)
            defer { pointers.deallocate() }
            for start in stride(from: 0, to: pcm.frames, by: 8192) {
                let count = min(8192, pcm.frames - start)
                let copies = channels.indices.map { channel in
                    let copy = UnsafeMutablePointer<Float>.allocate(capacity: count)
                    for frame in 0..<count { copy[frame] = channels[channel][start + frame] }
                    return copy
                }
                for (index, copy) in copies.enumerated() { pointers[index] = copy }
                analyzer.append(channelData: UnsafePointer(pointers), frameCount: count)
                copies.forEach { $0.deallocate() }
            }
            channels.removeAll()
            results.append(Loudness(name: name, measurement: analyzer.finish()))
        }
        try write(results, to: "loudness.json")
    }

    /// From the start, and again after a jump.
    func testDecodeFiles() throws {
        struct Decoded: Codable {
            let entry: Entry
            let codec: String
            let bitDepth: Int
        }
        let folder = try XCTUnwrap(input).appendingPathComponent("decode")
        var results: [Decoded] = []
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let resource = try AudioDecoderFactory.open(file)
            for start in [Int64(0), 100_003] {
                let source = resource.makeProvider()
                if start > 0 { try source.seek(to: start) }
                var data: [Float] = []
                while let chunk = try source.nextChunk(maxFrames: 8192) { data += chunk.data }
                let channels = source.sourceChannelCount
                let pcm = CanonicalPCM(frames: data.count / channels, channelCount: channels, sampleRate: source.sourceSampleRate, data: [])
                results.append(Decoded(
                    entry: try keep(data, name: "decode-\(file.lastPathComponent)-\(start)", like: pcm, latency: 0, processor: nil, meters: ""),
                    codec: resource.info.codec, bitDepth: resource.info.bitDepth))
            }
        }
        XCTAssertFalse(results.isEmpty)
        try write(results, to: "decode.json")
    }

    // MARK: - Speed

    /// The time each block of the renderer's size takes, five rounds of each.
    func testMeasureSpeed() throws {
        let one = Self.signal(rate: 48_000, channels: 2)
        let signal = CanonicalPCM(frames: one.frames * 2, channelCount: 2, sampleRate: 48_000, data: one.data + one.data)
        var timings: [Timing] = []
        // Interleaved, so that a busy moment does not fall on one effect alone.
        for round in 1...5 {
            for effect in Self.effects() where effect.configuration.enabled {
                let processor = AudioDSPProcessor(configuration: effect.configuration, format: Self.format(signal), context: effect.context)
                let latency = processor.processingLatencyFrames
                let blocks = stride(from: 0, to: signal.frames - 2048, by: 2048).map { position in
                    (signal.slice(frameOffset: position, frameCount: 2048),
                     latency > 0 ? signal.slice(frameOffset: position + 2048, frameCount: latency) : nil)
                }
                var times: [Double] = []
                times.reserveCapacity(blocks.count)
                let before = Self.work()
                for (block, ahead) in blocks {
                    let start = DispatchTime.now().uptimeNanoseconds
                    let result = processor.process(block, lookahead: ahead)
                    let end = DispatchTime.now().uptimeNanoseconds
                    precondition(result.frames == 2048)
                    times.append(Double(end - start) / 1000)
                }
                let after = Self.work(), count = Double(blocks.count)
                // The first blocks fill caches and buffers.
                times = Array(times.dropFirst(8)).sorted()
                timings.append(Timing(
                    name: effect.name, round: round, blocks: times.count, meanMicroseconds: times.reduce(0, +) / Double(times.count),
                    medianMicroseconds: times[times.count / 2], p99Microseconds: times[Int(Double(times.count - 1) * 0.99)], maxMicroseconds: times.last ?? 0,
                    cycles: Double(after.cycles - before.cycles) / count, instructions: Double(after.instructions - before.instructions) / count))
            }
        }
        try write(timings, to: "speed.json")
    }

    /// What this process has done so far.
    private static func work() -> (cycles: UInt64, instructions: UInt64) {
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        precondition(result == 0)
        return (usage.ri_cycles, usage.ri_instructions)
    }

    // MARK: - Rendering

    private func process(_ signal: CanonicalPCM, at position: Int, _ count: Int, by processor: AudioDSPProcessor) -> CanonicalPCM {
        let latency = processor.processingLatencyFrames, next = position + count
        let ahead = latency > 0 && next < signal.frames ? signal.slice(frameOffset: next, frameCount: latency) : nil
        return processor.process(signal.slice(frameOffset: position, frameCount: count), lookahead: ahead)
    }

    private func render(_ effect: Effect, _ signal: CanonicalPCM, name: String) throws -> Entry {
        let processor = AudioDSPProcessor(configuration: effect.configuration, format: Self.format(signal), context: effect.context)
        var rendered: [Float] = []
        rendered.reserveCapacity(signal.data.count)
        var meters = SHA256()
        var position = 0, block = 0
        while position < signal.frames {
            let count = min(Self.blocks[block % Self.blocks.count], signal.frames - position)
            rendered += process(signal, at: position, count, by: processor).data
            for reading in processor.meterReadingsByChunk().joined() {
                reading.values.withUnsafeBytes { meters.update(bufferPointer: $0) }
            }
            position += count
            block += 1
        }
        return try keep(rendered, name: name, like: signal, latency: processor.processingLatencyFrames, processor: processor,
                        meters: Self.hex(meters.finalize()))
    }

    private func keep(_ data: [Float], name: String, like pcm: CanonicalPCM, latency: Int, processor: AudioDSPProcessor?, meters: String) throws -> Entry {
        let bytes = data.withUnsafeBytes { Data($0) }
        try bytes.write(to: output.appendingPathComponent(name + ".f32"))
        return Entry(name: name, frames: data.count / pcm.channelCount, channels: pcm.channelCount, sampleRate: pcm.sampleRate, latency: latency,
                     sha256: Self.hex(SHA256.hash(data: bytes)), meters: meters,
                     diagnostics: (processor?.diagnostics ?? []).map(\.code).sorted())
    }

    private func write(_ value: some Encodable, to name: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(value).write(to: output.appendingPathComponent(name))
    }

    private static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }

    // MARK: - Input

    private func musicFiles() throws -> [(String, CanonicalPCM)] {
        guard let folder = input?.appendingPathComponent("music") else { return [] }
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { url in
                let file = try AVAudioFile(forReading: url)
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
                try file.read(into: buffer)
                let channels = Int(buffer.format.channelCount), frames = Int(buffer.frameLength)
                let samples = try XCTUnwrap(buffer.floatChannelData)
                var data = [Float](repeating: 0, count: frames * channels)
                for channel in 0..<channels { for frame in 0..<frames { data[frame * channels + channel] = samples[channel][frame] } }
                return (url.deletingPathExtension().lastPathComponent,
                        CanonicalPCM(frames: frames, channelCount: channels, sampleRate: buffer.format.sampleRate, data: data))
            }
    }

    private static func format(_ pcm: CanonicalPCM) -> DSPAudioFormat {
        DSPAudioFormat(sampleRate: pcm.sampleRate, channelCount: pcm.channelCount, rawLayoutData: nil,
                       channelLabels: pcm.channelCount == 1 ? [UInt32(kAudioChannelLabel_Mono)]
                           : [UInt32(kAudioChannelLabel_Left), UInt32(kAudioChannelLabel_Right)],
                       layoutIsKnown: true)
    }

    /// Silence, an impulse, a sweep, a sine, noise and a full-scale burst,
    /// with the channels apart from one another.
    private static func signal(rate: Double, channels: Int) -> CanonicalPCM {
        var data: [Float] = []
        var random: UInt64 = 0x9E37_79B9_7F4A_7C15
        func add(_ seconds: Double, _ value: (_ time: Double, _ frame: Int, _ channel: Int) -> Double) {
            for frame in 0..<Int(seconds * rate) {
                for channel in 0..<channels { data.append(Float(value(Double(frame) / rate, frame, channel))) }
            }
        }
        add(0.25) { _, _, _ in 0 }
        add(0.75) { _, frame, channel in frame == channel * 7 ? 0.9 : 0 }
        let top = min(rate * 0.45, 20_000), span = log(top / 20)
        add(2.5) { time, _, channel in 0.5 * sin(2 * .pi * 20 * 2.5 / span * (exp(time / 2.5 * span) - 1) + Double(channel) * 0.4) }
        add(0.75) { time, _, channel in 0.35 * sin(2 * .pi * (channel == 0 ? 63 : 997) * time) }
        add(1.5) { _, _, _ in
            random ^= random << 13
            random ^= random >> 7
            random ^= random << 17
            return (Double(random >> 11) / Double(1 << 53) * 2 - 1) * 0.4
        }
        add(0.25) { time, _, _ in sin(2 * .pi * 110 * time) }
        return CanonicalPCM(frames: data.count / channels, channelCount: channels, sampleRate: rate, data: data)
    }

    // MARK: - Settings

    private static func id(_ number: Int) -> UUID { UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", number))! }

    /// The equalizer runs only with exactly as many bands as the default has.
    private static func bands(gain: Double) -> [DSPParametricEQBand] {
        let used = [DSPParametricEQBand(enabled: true, type: .lowShelf, frequencyHz: 90, gainDB: gain),
                    DSPParametricEQBand(enabled: true, type: .bell, frequencyHz: 1_000, gainDB: -gain / 2, q: 1.4),
                    DSPParametricEQBand(enabled: true, type: .highShelf, frequencyHz: 9_000, gainDB: gain / 2),
                    DSPParametricEQBand(enabled: true, type: .notch, frequencyHz: 3_100, gainDB: 0, q: 4)]
        return used + DSPParametricEQBand.defaultBands.dropFirst(used.count)
    }

    private static func node(_ parameters: some DSPEffectParameterSet, _ number: Int) -> DSPNodeConfiguration {
        .effect(parameters, nodeID: id(number), enabled: true)
    }

    private static func effects() -> [Effect] {
        var headphoneClassic = DSPClassicBassParameters()
        headphoneClassic.target = .headphones
        headphoneClassic.cutoffHz = 50
        headphoneClassic.retainsRealBass = true
        var headphoneHybrid = DSPHybridBassParameters()
        headphoneHybrid.target = .headphones
        headphoneHybrid.cutoffHz = 50
        headphoneHybrid.retainsRealBass = true
        var studio = DSPSpatialAudioParameters()
        studio.room = .studio
        var lookahead = DSPCompressorParameters(style: .gentle)
        lookahead.lookaheadMs = 5
        let eq = DSPNodeConfiguration.parametricEQ(nodeID: id(1), bands: bands(gain: 6))
        let plainScript = DSPNodeConfiguration.script(nodeID: id(2), parameters: DSPScriptNodeParameters(source: """
        param gainDB(-24, 12) = -4;
        prepare { let gain = dbToGain(gainDB); }
        process { output = input * gain; }
        """))
        let latentScript = DSPNodeConfiguration.script(nodeID: id(3), parameters: DSPScriptNodeParameters(source: """
        latency 64;
        state level = 0;
        process { level = level * 0.999 + input * 0.001; output = delay(input, 64) - level; }
        """))
        let single: [(String, [DSPNodeConfiguration])] = [
            ("eq", [eq]),
            ("classicBass", [node(DSPClassicBassParameters(), 10)]),
            ("classicBassHeadphones", [node(headphoneClassic, 11)]),
            ("hybridBass", [node(DSPHybridBassParameters(), 12)]),
            ("hybridBassHeadphones", [node(headphoneHybrid, 13)]),
            ("stereoWidth", [node(DSPStereoWidthParameters(), 14)]),
            ("crossfeed", [node(DSPCrossfeedParameters(strength: .strong), 15)]),
            ("spatial", [node(DSPSpatialAudioParameters(), 16)]),
            ("spatialStudio", [node(studio, 17)]),
            ("tubeClassic2x", [.tube(nodeID: id(18), parameters: DSPTubeParameters(mode: .classic, mix: 0.8))]),
            ("tubeHifi4x", [.tube(nodeID: id(19), quality: "oversampling4x")]),
            ("compressorNight", [node(DSPCompressorParameters(style: .night), 20)]),
            ("compressorLookahead", [node(lookahead, 21)]),
            ("script", [plainScript]),
            ("scriptLatency", [latentScript]),
        ] + DSPReverbSpace.allCases.enumerated().map { index, space in
            ("reverb-\(space.rawValue)", [node(DSPReverbParameters(space: space), 30 + index)])
        }
        func enabled(_ nodes: [DSPNodeConfiguration]) -> AudioDSPConfiguration { AudioDSPConfiguration(enabled: true, nodes: nodes) }
        var result = [Effect(name: "off", configuration: AudioDSPConfiguration(enabled: false, nodes: [eq]))]
        result.append(Effect(name: "empty", configuration: enabled([])))
        result += single.map { Effect(name: $0.0, configuration: enabled($0.1)) }

        let calibration = EqualLoudnessCalibration(
            deviceKey: "baseline", deviceName: "Baseline", axis: .decibels,
            points: [(0.0, 0.0, 0.0), (-12, 4, 2), (-24, 8, 4), (6, -2, -1)].map {
                EqualLoudnessCalibrationPoint(coordinate: $0.0, bassDB: $0.1, trebleDB: $0.2)
            }, createdAt: Date(timeIntervalSince1970: 0))
        var loud = enabled([eq])
        loud.equalLoudness = DSPEqualLoudnessStage(enabled: true, calibration: calibration)
        result.append(Effect(name: "equalLoudness", configuration: loud, context: DSPEqualLoudnessContext(
            deviceKey: "baseline", override: DSPEqualLoudnessGains(bassDB: 6, trebleDB: 3))))

        result.append(Effect(name: "listening", configuration: enabled([
            eq, node(DSPHybridBassParameters(), 12), node(DSPStereoWidthParameters(), 14), node(DSPCompressorParameters(style: .gentle), 22),
        ])))
        result.append(Effect(name: "everything", configuration: enabled([
            eq, plainScript, node(DSPClassicBassParameters(), 10), node(DSPCompressorParameters(style: .night), 20),
            .tube(nodeID: id(18)), node(DSPStereoWidthParameters(), 14), node(DSPCrossfeedParameters(), 15),
            node(DSPReverbParameters(space: .room), 40), latentScript,
        ])))
        return result
    }
}
