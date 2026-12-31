import AVFoundation
import XCTest
@testable import kmgccc_player
@testable import MuciAudio

/// Behavioural tests for the two virtual-bass kernels. They render offline
/// and measure the same quantities the maintainer harness reports:
/// dry/wet alignment, the f1+f2 sum tone, level tracking, the alias band
/// and the static peak reserve.
final class AudioDSPVirtualBassKernelTests: XCTestCase {
    private let sampleRate = 48_000.0

    // MARK: - Fixtures

    private var monoFormat: DSPAudioFormat {
        DSPAudioFormat(sampleRate: sampleRate, channelCount: 1, rawLayoutData: nil,
                       channelLabels: nil, layoutIsKnown: false)
    }

    /// The bass node renders the front stereo pair, so the processor only keeps
    /// it when the format declares one.
    private var stereoFormat: DSPAudioFormat {
        DSPAudioFormat(sampleRate: sampleRate, channelCount: 2, rawLayoutData: nil,
                       channelLabels: [UInt32(kAudioChannelLabel_Left), UInt32(kAudioChannelLabel_Right)],
                       layoutIsKnown: true)
    }

    private func stereoInterleaved(frames: Int, offset: Int, source: [Float]) -> CanonicalPCM {
        var data = [Float](repeating: 0, count: frames * 2)
        for index in 0..<frames {
            let value = source[offset + index]
            data[index * 2] = value
            data[index * 2 + 1] = value
        }
        return CanonicalPCM(frames: frames, channelCount: 2, sampleRate: sampleRate, data: data)
    }

    private func classic(intensity: Double = 0.5, cutoff: Double = 80,
                         retainsRealBass: Bool = false, impactDB: Double = -12) -> DSPClassicBassKernel {
        var parameters = DSPClassicBassParameters()
        parameters.target = .speakers
        parameters.intensity = intensity
        parameters.cutoffHz = cutoff
        parameters.retainsRealBass = retainsRealBass
        parameters.impactDB = impactDB
        parameters.targetSettings[parameters.target.rawValue] = parameters.currentSettings
        return DSPClassicBassKernel(format: monoFormat, selectedChannels: [true],
                                    parameters: parameters)!
    }

    private func hybrid(intensity: Double = 0.5, cutoff: Double = 80,
                        retainsRealBass: Bool = false, impact: Double = 0.5) -> DSPHybridBassKernel {
        var parameters = DSPHybridBassParameters()
        parameters.target = .speakers
        parameters.intensity = intensity
        parameters.cutoffHz = cutoff
        parameters.retainsRealBass = retainsRealBass
        parameters.impact = impact
        parameters.targetSettings[parameters.target.rawValue] = parameters.currentSettings
        return DSPHybridBassKernel(format: monoFormat, selectedChannels: [true],
                                   parameters: parameters)!
    }

    private func sine(_ frequency: Double, dbfs: Double, seconds: Double) -> [Double] {
        let amplitude = pow(10, dbfs / 20)
        return (0..<Int(seconds * sampleRate)).map {
            amplitude * sin(2 * Double.pi * frequency * Double($0) / sampleRate)
        }
    }

    private func renderClassic(_ kernel: inout DSPClassicBassKernel, _ input: [Double]) -> [Double] {
        var output = input
        kernel.process(&output, frames: output.count, channels: 1)
        return output
    }

    private func renderHybrid(_ kernel: inout DSPHybridBassKernel, _ input: [Double]) -> [Double] {
        var output = input
        kernel.process(&output, frames: output.count, channels: 1)
        return output
    }

    /// Pull a block back by its declared latency, as the renderer's lookahead
    /// does, so it is comparable with the unprocessed input.
    private func compensated(_ values: [Double], frames: Int) -> [Double] {
        guard frames > 0, frames < values.count else { return values }
        var output = Array(values[frames...])
        output.append(contentsOf: [Double](repeating: 0, count: frames))
        return output
    }

    private func amplitude(_ values: [Double], frequency: Double,
                           from: Int, to: Int) -> Double {
        var real = 0.0
        var imaginary = 0.0
        var windowSum = 0.0
        let omega = 2 * Double.pi * frequency / sampleRate
        let count = to - from
        for index in 0..<count {
            let window = 0.5 - 0.5 * cos(2 * Double.pi * Double(index) / Double(max(1, count - 1)))
            windowSum += window
            let phase = omega * Double(from + index)
            real += values[from + index] * window * cos(phase)
            imaginary -= values[from + index] * window * sin(phase)
        }
        return windowSum > 0 ? 2 * hypot(real, imaginary) / windowSum : 0
    }

    private func db(_ value: Double) -> Double { 20 * log10(max(value, 1e-12)) }

    private func rms(_ values: ArraySlice<Double>) -> Double {
        values.isEmpty ? 0 : sqrt(values.reduce(0) { $0 + $1 * $1 } / Double(values.count))
    }

    /// Envelope onset of a note, used to compare the dry and wet paths.
    private func onsetFrame(_ values: [Double]) -> Int {
        let coefficient = 1 - exp(-1 / (0.001 * sampleRate))
        var state = 0.0
        var envelope = [Double](repeating: 0, count: values.count)
        for index in values.indices {
            state += (abs(values[index]) - state) * coefficient
            envelope[index] = state
        }
        let peak = envelope.max() ?? 0
        return envelope.firstIndex { $0 >= 0.5 * peak } ?? 0
    }

    /// Wet-vs-dry onset lag of a 50 Hz note at the given parameters.
    private func harmonicOnsetLag(algorithm: String) -> Double {
        let start = Int(0.2 * sampleRate)
        let count = Int(1.4 * sampleRate)
        let attack = Int(0.008 * sampleRate)
        var input = [Double](repeating: 0, count: count)
        for index in start..<count {
            let ramp = index - start < attack
                ? 0.5 - 0.5 * cos(Double.pi * Double(index - start) / Double(attack))
                : 1.0
            input[index] = 0.2 * ramp * sin(2 * Double.pi * 50 * Double(index - start) / sampleRate)
        }

        let latency = algorithm == "classic" ? classic().latencyFrames : hybrid().latencyFrames
        let full: [Double]
        let dry: [Double]
        if algorithm == "classic" {
            var kernel = self.classic()
            full = compensated(renderClassic(&kernel, input), frames: latency)
            var reference = self.classic(intensity: 0)
            dry = renderClassic(&reference, input)
        } else {
            var kernel = self.hybrid()
            full = compensated(renderHybrid(&kernel, input), frames: latency)
            var reference = self.hybrid(intensity: 0)
            dry = renderHybrid(&reference, input)
        }
        var wet = [Double](repeating: 0, count: count)
        for index in 0..<count { wet[index] = full[index] - dry[index] }
        return Double(onsetFrame(wet) - onsetFrame(dry)) / sampleRate * 1_000
    }

    // MARK: - Alignment

    func testClassicDryPathCarriesTheDeclaredLatency() {
        let kernel = classic()
        XCTAssertGreaterThan(kernel.latencyFrames, 0)

        let count = 1 << 13
        let position = 1_000
        var impulse = [Double](repeating: 0, count: count)
        impulse[position] = 0.5
        var render = classic(retainsRealBass: true)
        let output = renderClassic(&render, impulse)
        let peakFrame = output.indices.max { abs(output[$0]) < abs(output[$1]) } ?? -1
        XCTAssertLessThanOrEqual(abs(peakFrame - (position + render.latencyFrames)), 2)
    }

    func testHybridDryPathCarriesTheDeclaredLatency() {
        let kernel = hybrid()
        XCTAssertGreaterThan(kernel.latencyFrames, 0)
        var render = hybrid(retainsRealBass: true)
        let count = 1 << 13
        let position = 1_000
        var impulse = [Double](repeating: 0, count: count)
        impulse[position] = 0.5
        let output = renderHybrid(&render, impulse)
        let peakFrame = output.indices.max { abs(output[$0]) < abs(output[$1]) } ?? -1
        XCTAssertLessThanOrEqual(abs(peakFrame - (position + render.latencyFrames)), 2)
    }

    func testHarmonicOnsetStaysWithinThreeMillisecondsOfTheDryPath() {
        let classicLag = harmonicOnsetLag(algorithm: "classic")
        XCTAssertLessThan(abs(classicLag), 3, "classic wet onset lag \(classicLag) ms")
        let hybridLag = harmonicOnsetLag(algorithm: "hybrid")
        XCTAssertLessThan(abs(hybridLag), 3, "hybrid wet onset lag \(hybridLag) ms")
    }

    func testZeroIntensityDeclaresNoLatency() {
        // With no harmonics there is nothing to align, and the renderer must
        // not compensate a dry crossover that is not delayed.
        XCTAssertEqual(classic(intensity: 0).latencyFrames, 0)
        XCTAssertEqual(hybrid(intensity: 0).latencyFrames, 0)
        XCTAssertEqual(classic(intensity: 0, retainsRealBass: true).latencyFrames, 0)
        XCTAssertEqual(hybrid(intensity: 0, retainsRealBass: true).latencyFrames, 0)
    }

    // MARK: - Intermodulation

    func testTwoToneSumToneIsGoneAndOddHarmonicsRemain() {
        let count = Int(3 * sampleRate)
        let input = (0..<count).map { index -> Double in
            let time = Double(index) / sampleRate
            let level = pow(10, -12.0 / 20)
            return level * (sin(2 * Double.pi * 45 * time) + sin(2 * Double.pi * 60 * time))
        }
        let from = Int(0.6 * sampleRate)
        let to = Int(2.8 * sampleRate)
        let reference = amplitude(input, frequency: 45, from: from, to: to)

        func check(_ output: [Double], _ name: String) {
            let sum105 = db(amplitude(output, frequency: 105, from: from, to: to) / reference)
            let third = db(amplitude(output, frequency: 135, from: from, to: to) / reference)
            XCTAssertLessThan(sum105, -60, "\(name) 105 Hz sum tone \(sum105) dBc")
            XCTAssertGreaterThan(third, -40, "\(name) third harmonic \(third) dBc")
        }
        var classicKernel = classic()
        check(renderClassic(&classicKernel, input), "classic")
        var hybridKernel = hybrid()
        check(renderHybrid(&hybridKernel, input), "hybrid")
    }

    // MARK: - Level and peak

    func testOutputTracksInputLevelWithinHalfADB() {
        for name in ["classic", "hybrid"] {
            var gains: [Double] = []
            for level in [-30.0, -20.0, -10.0, -6.0] {
                let input = sine(50, dbfs: level, seconds: 2)
                let from = Int(0.5 * sampleRate)
                let to = Int(1.8 * sampleRate)
                let output: [Double]
                if name == "classic" {
                    var kernel = classic()
                    output = renderClassic(&kernel, input)
                } else {
                    var kernel = hybrid()
                    output = renderHybrid(&kernel, input)
                }
                gains.append(db(rms(output[from..<to])) - db(rms(input[from..<to])))
            }
            let spread = (gains.max() ?? 0) - (gains.min() ?? 0)
            XCTAssertLessThan(spread, 0.5, "\(name) level spread \(spread) dB")
        }
    }

    func testDeclaredPeakReserveCoversAFullScaleBassTone() {
        for frequency in [50.0, 60.0] {
            let input = sine(frequency, dbfs: 0, seconds: 1)
            for name in ["classic", "hybrid"] {
                let output: [Double]
                let reserve: Double
                if name == "classic" {
                    var kernel = classic()
                    reserve = kernel.peakResponseDB
                    output = renderClassic(&kernel, input)
                } else {
                    var kernel = hybrid()
                    reserve = kernel.peakResponseDB
                    output = renderHybrid(&kernel, input)
                }
                let measured = db(output.map(abs).max() ?? 0)
                XCTAssertGreaterThanOrEqual(reserve + 0.01, measured,
                                            "\(name) \(Int(frequency)) Hz reserve \(reserve) < \(measured)")
            }
        }
    }

    // MARK: - Alias band

    func testBassKernelsLeaveTheAliasBandClean() throws {
        let input = sine(50, dbfs: -1, seconds: 2)
        for name in ["classic", "hybrid"] {
            let output: [Double]
            if name == "classic" {
                var kernel = classic()
                output = renderClassic(&kernel, input)
            } else {
                var kernel = hybrid()
                output = renderHybrid(&kernel, input)
            }
            // Windowed DFT of the 8-16 kHz band against the fundamental.
            let band = try aliasBandLevel(output)
            XCTAssertLessThan(band, -100, "\(name) alias band \(band) dBc")
        }
    }

    private func aliasBandLevel(_ values: [Double]) throws -> Double {
        let count = 1 << 15
        let start = Int(0.4 * sampleRate)
        var real = [Double](repeating: 0, count: count)
        var imaginary = [Double](repeating: 0, count: count)
        for index in 0..<count {
            let window = 0.5 - 0.5 * cos(2 * Double.pi * Double(index) / Double(count - 1))
            real[index] = values[start + index] * window
        }
        fftInPlace(&real, &imaginary)
        var bandPower = 0.0
        var fundamentalPower = 0.0
        for bin in 1...(count / 2) {
            let frequency = Double(bin) * sampleRate / Double(count)
            let power = real[bin] * real[bin] + imaginary[bin] * imaginary[bin]
            if (8_000...16_000).contains(frequency) { bandPower += power }
            if (45...55).contains(frequency) { fundamentalPower += power }
        }
        return 10 * log10(max(bandPower, 1e-30) / max(fundamentalPower, 1e-30))
    }

    /// In-place radix-2 FFT; enough for the band-power ratio above.
    private func fftInPlace(_ real: inout [Double], _ imaginary: inout [Double]) {
        let count = real.count
        var level = 0
        while count > 1 << level { level += 1 }
        XCTAssertEqual(1 << level, count)
        var swapIndex = 0
        for index in 1..<count {
            var bit = count >> 1
            while swapIndex & bit != 0 {
                swapIndex ^= bit
                bit >>= 1
            }
            swapIndex |= bit
            if index < swapIndex {
                real.swapAt(index, swapIndex)
                imaginary.swapAt(index, swapIndex)
            }
        }
        var length = 2
        while length <= count {
            let angle = -2 * Double.pi / Double(length)
            let stepReal = cos(angle)
            let stepImaginary = sin(angle)
            var start = 0
            while start < count {
                var twiddleReal = 1.0
                var twiddleImaginary = 0.0
                for offset in 0..<(length / 2) {
                    let evenReal = real[start + offset]
                    let evenImaginary = imaginary[start + offset]
                    let oddReal = real[start + offset + length / 2] * twiddleReal
                        - imaginary[start + offset + length / 2] * twiddleImaginary
                    let oddImaginary = real[start + offset + length / 2] * twiddleImaginary
                        + imaginary[start + offset + length / 2] * twiddleReal
                    real[start + offset] = evenReal + oddReal
                    imaginary[start + offset] = evenImaginary + oddImaginary
                    real[start + offset + length / 2] = evenReal - oddReal
                    imaginary[start + offset + length / 2] = evenImaginary - oddImaginary
                    let nextReal = twiddleReal * stepReal - twiddleImaginary * stepImaginary
                    twiddleImaginary = twiddleReal * stepImaginary + twiddleImaginary * stepReal
                    twiddleReal = nextReal
                }
                start += length
            }
            length <<= 1
        }
    }

    // MARK: - Chain compensation

    func testProcessorCompensatesTheDeclaredBassLatency() {
        let node = DSPNodeConfiguration.classicBass(
            parameters: classicParametersWithRetainedBass()
        )
        // The bass node renders the front stereo pair, so a mono format drops
        // it during preparation and the chain declares no latency at all.
        let processor = AudioDSPProcessor(
            configuration: AudioDSPConfiguration(
                enabled: true,
                headroom: DSPHeadroomConfiguration(mode: .off),
                nodes: [node],
                limiter: DSPLimiterConfiguration(enabled: false)
            ),
            format: stereoFormat
        )
        let latency = processor.processingLatencyFrames
        XCTAssertGreaterThan(latency, 0)

        // A full lookahead makes the first blocks map back to input time.
        let totalFrames = 4_096
        let impulseFrame = 1_000
        var source = [Float](repeating: 0, count: totalFrames)
        source[impulseFrame] = 0.8
        var collected = [Float]()
        let block = 512
        var offset = 0
        while offset < totalFrames {
            let end = min(totalFrames, offset + block)
            let input = stereoInterleaved(frames: end - offset, offset: offset, source: source)
            let futureStart = end
            let futureEnd = min(totalFrames, end + latency + block)
            let lookahead: CanonicalPCM? = futureEnd > futureStart
                ? stereoInterleaved(frames: futureEnd - futureStart, offset: futureStart, source: source)
                : nil
            let output = processor.process(input, lookahead: lookahead)
            collected.append(contentsOf: stride(from: 0, to: output.data.count, by: 2).map { output.data[$0] })
            offset = end
        }
        let peakFrame = collected.indices.max { abs(collected[$0]) < abs(collected[$1]) } ?? -1
        XCTAssertLessThanOrEqual(abs(peakFrame - impulseFrame), 2)
    }

    private func classicParametersWithRetainedBass() -> DSPClassicBassParameters {
        var parameters = DSPClassicBassParameters()
        parameters.target = .speakers
        parameters.intensity = 0.5
        parameters.cutoffHz = 80
        parameters.retainsRealBass = true
        parameters.impactDB = -12
        parameters.targetSettings[parameters.target.rawValue] = parameters.currentSettings
        return parameters
    }
}
