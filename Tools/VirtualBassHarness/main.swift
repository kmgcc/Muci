import Accelerate
import Foundation

// Offline measurement harness for the virtual-bass kernels.
//
// It renders deterministic signals through the production kernels and
// measures tonal levels, intermodulation, high-band residue, level tracking,
// peak and the dry/wet impulse-response delay. Baselines and reworked builds
// are compared from the same source so the numbers are comparable.
//
// Usage: VirtualBassHarness <outDir>

// MARK: - Basic DSP helpers

func db(_ value: Double) -> Double { 20 * log10(max(value, 1e-12)) }

func dbfs(_ value: Double) -> String { String(format: "%.2f", value) }

func rms(_ x: ArraySlice<Double>) -> Double {
    guard !x.isEmpty else { return 0 }
    var sum = 0.0
    for v in x { sum += v * v }
    return sqrt(sum / Double(x.count))
}

func peak(_ x: ArraySlice<Double>) -> Double {
    var m = 0.0
    for v in x { m = max(m, abs(v)) }
    return m
}

func rmsDB(_ x: ArraySlice<Double>) -> Double { db(rms(x)) }

func peakDB(_ x: ArraySlice<Double>) -> Double { db(peak(x)) }

/// Amplitude of a sinusoid at `f`, measured with a Hann window. For an
/// integer number of input cycles this equals the input amplitude.
func toneAmplitude(_ x: [Double], sampleRate: Double, frequency: Double, from: Int, to: Int) -> Double {
    guard frequency > 0, to > from + 8 else { return 0 }
    let n = to - from
    let w = 2 * Double.pi * frequency / sampleRate
    var re = 0.0
    var im = 0.0
    var windowSum = 0.0
    var dw = 0.0
    let step = 2 * Double.pi / Double(n - 1)
    for i in 0..<n {
        let win = 0.5 - 0.5 * cos(dw)
        dw += step
        windowSum += win
        let v = x[from + i] * win
        let phase = w * Double(from + i)
        re += v * cos(phase)
        im -= v * sin(phase)
    }
    guard windowSum > 0 else { return 0 }
    return 2 * hypot(re, im) / windowSum
}

func toneDBc(_ x: [Double], sampleRate: Double, frequency: Double, reference: Double,
             from: Int, to: Int) -> Double {
    let a = toneAmplitude(x, sampleRate: sampleRate, frequency: frequency, from: from, to: to)
    return db(a / max(reference, 1e-12))
}

// MARK: - FFT (radix-2) for band ratios

func fft(_ input: [Double]) -> [(re: Double, im: Double)] {
    var n = 1
    while n < input.count { n <<= 1 }
    var re = [Double](repeating: 0, count: n)
    var im = [Double](repeating: 0, count: n)
    for i in 0..<input.count { re[i] = input[i] }
    var j = 0
    for i in 1..<n {
        var bit = n >> 1
        while j & bit != 0 {
            j ^= bit
            bit >>= 1
        }
        j |= bit
        if i < j {
            re.swapAt(i, j)
            im.swapAt(i, j)
        }
    }
    var length = 2
    while length <= n {
        let angle = -2 * Double.pi / Double(length)
        let wlenRe = cos(angle)
        let wlenIm = sin(angle)
        var i = 0
        while i < n {
            var wr = 1.0
            var wi = 0.0
            for k in 0..<(length / 2) {
                let uRe = re[i + k]
                let uIm = im[i + k]
                let vRe = re[i + k + length / 2] * wr - im[i + k + length / 2] * wi
                let vIm = re[i + k + length / 2] * wi + im[i + k + length / 2] * wr
                re[i + k] = uRe + vRe
                im[i + k] = uIm + vIm
                re[i + k + length / 2] = uRe - vRe
                im[i + k + length / 2] = uIm - vIm
                let nextWr = wr * wlenRe - wi * wlenIm
                wi = wr * wlenIm + wi * wlenRe
                wr = nextWr
            }
            i += length
        }
        length <<= 1
    }
    return (0..<n).map { (re[$0], im[$0]) }
}

/// Windowed band power relative to a reference band, in dB.
func bandRatioDB(_ x: [Double], sampleRate: Double, band: ClosedRange<Double>,
                 referenceBand: ClosedRange<Double>) -> Double {
    let n = 1 << 16
    guard x.count >= n else { return -999 }
    var w = [Double](repeating: 0, count: n)
    for i in 0..<n {
        let win = 0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(n - 1))
        w[i] = x[i] * win
    }
    let spectrum = fft(w)
    let binHz = sampleRate / Double(n)
    var bandPower = 0.0
    var refPower = 0.0
    for k in 0...(n / 2) {
        let f = Double(k) * binHz
        let p = spectrum[k].re * spectrum[k].re + spectrum[k].im * spectrum[k].im
        if band.contains(f) { bandPower += p }
        if referenceBand.contains(f) { refPower += p }
    }
    return 10 * log10(max(bandPower, 1e-30) / max(refPower, 1e-30))
}

/// Absolute RMS of a frequency band, in dBFS.
func bandRMSDBFS(_ x: [Double], sampleRate: Double, band: ClosedRange<Double>) -> Double {
    let n = 1 << 16
    guard x.count >= n else { return -999 }
    var w = [Double](repeating: 0, count: n)
    for i in 0..<n {
        let win = 0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(n - 1))
        w[i] = x[i] * win
    }
    let spectrum = fft(w)
    let binHz = sampleRate / Double(n)
    var power = 0.0
    var windowEnergy = 0.0
    for i in 0..<n {
        let win = 0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(n - 1))
        windowEnergy += win * win
    }
    for k in 1...(n / 2) {
        let f = Double(k) * binHz
        guard band.contains(f) else { continue }
        power += spectrum[k].re * spectrum[k].re + spectrum[k].im * spectrum[k].im
    }
    // Parseval: sum |X|^2 over positive bins equals half the windowed energy,
    // so scale the band power back to the mean square of the band.
    let meanSquare = 2 * power / (Double(n) * windowEnergy)
    return 10 * log10(max(meanSquare, 1e-30))
}

/// Band power relative to total power in dB (for noise-like material).
func bandShareDB(_ x: [Double], sampleRate: Double, band: ClosedRange<Double>) -> Double {
    let n = 1 << 16
    guard x.count >= n else { return -999 }
    var w = [Double](repeating: 0, count: n)
    for i in 0..<n {
        let win = 0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(n - 1))
        w[i] = x[i] * win
    }
    let spectrum = fft(w)
    let binHz = sampleRate / Double(n)
    var bandPower = 0.0
    var total = 0.0
    for k in 1...(n / 2) {
        let f = Double(k) * binHz
        let p = spectrum[k].re * spectrum[k].re + spectrum[k].im * spectrum[k].im
        total += p
        if band.contains(f) { bandPower += p }
    }
    return 10 * log10(max(bandPower, 1e-30) / max(total, 1e-30))
}

// MARK: - Signals

func tone(frequency: Double, dbfs: Double, seconds: Double, sampleRate: Double) -> [Double] {
    let amplitude = pow(10, dbfs / 20)
    let count = Int(seconds * sampleRate)
    return (0..<count).map { amplitude * sin(2 * Double.pi * frequency * Double($0) / sampleRate) }
}

func twoTone(_ f1: Double, _ f2: Double, perToneDBFS: Double, seconds: Double, sampleRate: Double) -> [Double] {
    let a = pow(10, perToneDBFS / 20)
    let count = Int(seconds * sampleRate)
    return (0..<count).map {
        let t = Double($0) / sampleRate
        return a * (sin(2 * Double.pi * f1 * t) + sin(2 * Double.pi * f2 * t))
    }
}

/// 40 Hz drum hits: exponentially decaying sine, one hit per 1.5 s.
func drum(frequency: Double, peakDBFS: Double, seconds: Double, sampleRate: Double) -> [Double] {
    let amplitude = pow(10, peakDBFS / 20)
    let count = Int(seconds * sampleRate)
    var out = [Double](repeating: 0, count: count)
    var hit = 0.35
    while hit < seconds - 0.2 {
        let start = Int(hit * sampleRate)
        let length = min(count - start, Int(0.35 * sampleRate))
        for i in 0..<length {
            let t = Double(i) / sampleRate
            let envelope = exp(-t / 0.055)
            // A short pitch fall on the attack keeps it drum-like.
            let f = frequency * (1 + 0.6 * exp(-t / 0.012))
            out[start + i] += amplitude * envelope * sin(2 * Double.pi * f * t)
        }
        hit += 1.5
    }
    return out
}

/// Synthetic music bed: a four-note bass line with kick transients and a
/// quiet mid pad, so the added harmonics can be auditioned in context.
func musicBed(seconds: Double, sampleRate: Double) -> [Double] {
    let count = Int(seconds * sampleRate)
    var out = [Double](repeating: 0, count: count)
    let notes: [(Double, Double, Double)] = [
        (41.20, 0.00, 1.0), (55.00, 0.75, 0.9), (61.74, 1.5, 0.9), (82.41, 2.25, 0.8),
        (41.20, 3.0, 1.0), (49.00, 3.6, 0.9), (73.42, 4.2, 0.8), (55.00, 4.8, 1.0),
    ]
    for (frequency, start, level) in notes {
        let begin = Int(start * sampleRate)
        let length = min(count - begin, Int(1.1 * sampleRate))
        for i in 0..<length {
            let t = Double(i) / sampleRate
            let envelope = min(1, t / 0.005) * exp(-t / 0.45)
            out[begin + i] += 0.24 * level * envelope * sin(2 * Double.pi * frequency * t)
        }
        // Kick under the first note of each bar.
        if start == 0 || start == 3.0 {
            let length = min(count - begin, Int(0.3 * sampleRate))
            for i in 0..<length {
                let t = Double(i) / sampleRate
                let envelope = exp(-t / 0.05)
                out[begin + i] += 0.30 * envelope * sin(2 * Double.pi * 55 * t * (1 + 0.8 * exp(-t / 0.01)))
            }
        }
    }
    // Mid pad, louder than the bass so masking is realistic.
    for i in 0..<count {
        let t = Double(i) / sampleRate
        let envelope = 0.5 + 0.5 * sin(2 * Double.pi * 0.25 * t)
        out[i] += 0.035 * envelope * (sin(2 * Double.pi * 220 * t) + 0.7 * sin(2 * Double.pi * 330 * t)
            + 0.5 * sin(2 * Double.pi * 440 * t))
    }
    return out
}

// MARK: - WAV I/O

func loadWAVFloatMono(_ path: String) -> (sampleRate: Double, samples: [Double])? {
    guard let data = FileManager.default.contents(atPath: path) else { return nil }
    guard data.count > 44, String(data: data[0..<4], encoding: .ascii) == "RIFF",
          String(data: data[8..<12], encoding: .ascii) == "WAVE" else { return nil }
    var position = 12
    var channels = 1
    var sampleRate = 44100.0
    var bits = 32
    var payload = Data()
    while position + 8 <= data.count {
        let id = String(data: data[position..<position + 4], encoding: .ascii) ?? ""
        let size = Int(data[position + 4..<position + 8].withUnsafeBytes { $0.load(as: UInt32.self) })
        let body = position + 8
        guard body + size <= data.count else { break }
        if id == "fmt " {
            channels = Int(data[body + 2..<body + 4].withUnsafeBytes { $0.load(as: UInt16.self) })
            sampleRate = Double(data[body + 4..<body + 8].withUnsafeBytes { $0.load(as: UInt32.self) })
            bits = Int(data[body + 14..<body + 16].withUnsafeBytes { $0.load(as: UInt16.self) })
        } else if id == "data" {
            payload = data[body..<body + size]
        }
        position = body + size + (size & 1)
    }
    guard !payload.isEmpty, channels > 0 else { return nil }
    var samples: [Double] = []
    if bits == 32 {
        payload.withUnsafeBytes { raw in
            let values = raw.bindMemory(to: Float.self)
            for i in 0..<values.count { samples.append(Double(values[i])) }
        }
    } else if bits == 16 {
        payload.withUnsafeBytes { raw in
            let values = raw.bindMemory(to: Int16.self)
            for i in 0..<values.count { samples.append(Double(values[i]) / 32768.0) }
        }
    } else {
        return nil
    }
    if channels > 1 {
        var mono = [Double](repeating: 0, count: samples.count / channels)
        for i in 0..<mono.count {
            for c in 0..<channels { mono[i] += samples[i * channels + c] }
            mono[i] /= Double(channels)
        }
        samples = mono
    }
    return (sampleRate, samples)
}

func writeWAV24(_ samples: [Double], sampleRate: Double, to path: String) {
    let clamped = samples.map { max(-1, min(1, $0)) }
    var data = Data()
    func appendU32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    func appendU16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    let byteRate = UInt32(sampleRate) * 3
    data.append(contentsOf: Array("RIFF".utf8))
    appendU32(UInt32(36 + clamped.count * 3))
    data.append(contentsOf: Array("WAVEfmt ".utf8))
    appendU32(16)
    appendU16(1)
    appendU16(1)
    appendU32(UInt32(sampleRate))
    appendU32(byteRate)
    appendU16(3)
    appendU16(24)
    data.append(contentsOf: Array("data".utf8))
    appendU32(UInt32(clamped.count * 3))
    for value in clamped {
        let integer = Int32((value * 8_388_607).rounded())
        var le = integer.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0.prefix(3)) }
    }
    try? data.write(to: URL(fileURLWithPath: path))
}

// MARK: - Kernel configuration

func classicParameters(intensity: Double, cutoff: Double, retainsRealBass: Bool,
                       impactDB: Double) -> DSPClassicBassParameters {
    var parameters = DSPClassicBassParameters()
    parameters.target = .speakers
    parameters.intensity = intensity
    parameters.cutoffHz = cutoff
    parameters.retainsRealBass = retainsRealBass
    parameters.impactDB = impactDB
    parameters.targetSettings[parameters.target.rawValue] = parameters.currentSettings
    return parameters
}

func hybridParameters(intensity: Double, cutoff: Double, retainsRealBass: Bool,
                      impact: Double) -> DSPHybridBassParameters {
    var parameters = DSPHybridBassParameters()
    parameters.target = .speakers
    parameters.intensity = intensity
    parameters.cutoffHz = cutoff
    parameters.retainsRealBass = retainsRealBass
    parameters.impact = impact
    parameters.targetSettings[parameters.target.rawValue] = parameters.currentSettings
    return parameters
}

enum Algorithm: String, CaseIterable {
    case classic
    case hybrid
}

let monoFormat = DSPAudioFormat(
    sampleRate: 48_000, channelCount: 1, rawLayoutData: nil,
    channelLabels: nil, layoutIsKnown: false
)

func makeClassic(sampleRate: Double = 48_000, intensity: Double = 0.5, cutoff: Double = 80,
                 retainsRealBass: Bool = false, impactDB: Double = -12) -> DSPClassicBassKernel {
    let format = DSPAudioFormat(sampleRate: sampleRate, channelCount: 1, rawLayoutData: nil,
                                channelLabels: nil, layoutIsKnown: false)
    guard let kernel = DSPClassicBassKernel(
        format: format, selectedChannels: [true],
        parameters: classicParameters(intensity: intensity, cutoff: cutoff,
                                       retainsRealBass: retainsRealBass, impactDB: impactDB)
    ) else { fatalError("classic kernel init failed") }
    return kernel
}

func makeHybrid(sampleRate: Double = 48_000, intensity: Double = 0.5, cutoff: Double = 80,
                retainsRealBass: Bool = false, impact: Double = 0.5) -> DSPHybridBassKernel {
    let format = DSPAudioFormat(sampleRate: sampleRate, channelCount: 1, rawLayoutData: nil,
                                channelLabels: nil, layoutIsKnown: false)
    guard let kernel = DSPHybridBassKernel(
        format: format, selectedChannels: [true],
        parameters: hybridParameters(intensity: intensity, cutoff: cutoff,
                                      retainsRealBass: retainsRealBass, impact: impact)
    ) else { fatalError("hybrid kernel init failed") }
    return kernel
}

func renderClassic(_ kernel: inout DSPClassicBassKernel, _ input: [Double]) -> [Double] {
    var output = input
    kernel.process(&output, frames: output.count, channels: 1)
    return output
}

func renderHybrid(_ kernel: inout DSPHybridBassKernel, _ input: [Double]) -> [Double] {
    var output = input
    kernel.process(&output, frames: output.count, channels: 1)
    return output
}

func render(_ algorithm: Algorithm, _ input: [Double], sampleRate: Double,
            intensity: Double = 0.5, cutoff: Double = 80, retainsRealBass: Bool = false,
            impactDB: Double = -12, impact: Double = 0.5) -> [Double] {
    switch algorithm {
    case .classic:
        var kernel = makeClassic(sampleRate: sampleRate, intensity: intensity, cutoff: cutoff,
                                 retainsRealBass: retainsRealBass, impactDB: impactDB)
        return renderClassic(&kernel, input)
    case .hybrid:
        var kernel = makeHybrid(sampleRate: sampleRate, intensity: intensity, cutoff: cutoff,
                                retainsRealBass: retainsRealBass, impact: impact)
        return renderHybrid(&kernel, input)
    }
}

// MARK: - Impulse response delays

struct LatencyReport {
    var declaredFrames = 0
    var dryDelaySamples = 0.0
    var wetDelaySamples = 0.0
    var wetCentroidSamples = 0.0
    var wetPeak = 0.0
}

func impulseResponse(_ algorithm: Algorithm, sampleRate: Double, retainsRealBass: Bool,
                     cutoff: Double = 80) -> (dry: [Double], wet: [Double], report: LatencyReport) {
    let count = 1 << 14
    let position = 2_000
    var impulse = [Double](repeating: 0, count: count)
    impulse[position] = 0.5

    // The dry path alone is the same kernel at zero intensity.
    let dryOnly = render(algorithm, impulse, sampleRate: sampleRate, intensity: 0,
                         cutoff: cutoff, retainsRealBass: retainsRealBass)
    let full = render(algorithm, impulse, sampleRate: sampleRate, intensity: 0.5,
                      cutoff: cutoff, retainsRealBass: retainsRealBass)
    var wet = [Double](repeating: 0, count: count)
    for i in 0..<count { wet[i] = full[i] - dryOnly[i] }

    var report = LatencyReport()
    report.declaredFrames = retainsRealBass
        ? (algorithm == .classic ? makeClassic(sampleRate: sampleRate, retainsRealBass: true).latencyFrames
            : makeHybrid(sampleRate: sampleRate, retainsRealBass: true).latencyFrames)
        : (algorithm == .classic ? makeClassic(sampleRate: sampleRate).latencyFrames
            : makeHybrid(sampleRate: sampleRate).latencyFrames)
    report.dryDelaySamples = Double(peakIndex(dryOnly) - position)
    report.wetPeak = peak(wet[...])

    // Cross-correlate the wet response against the dry one: the lag of the
    // maximum is how far the harmonics trail the bass path.
    var bestLag = 0
    var best = -Double.infinity
    var bestValue = 0.0
    for lag in -200..<4_000 {
        var sum = 0.0
        var energy = 0.0
        for i in position..<min(count, position + 2_048) {
            let j = i + lag
            guard j >= 0, j < count else { continue }
            sum += dryOnly[i] * wet[j]
            energy += wet[j] * wet[j]
        }
        let score = sum / sqrt(max(energy, 1e-30))
        if score > best { best = score; bestLag = lag; bestValue = sum / max(energy, 1e-30) }
    }
    report.wetDelaySamples = Double(bestLag)
    // Energy centroid after the impulse, for a group-delay-like figure.
    var weighted = 0.0
    var total = 0.0
    for i in position..<min(count, position + 4_000) {
        let e = wet[i] * wet[i]
        weighted += e * Double(i - position)
        total += e
    }
    report.wetCentroidSamples = total > 0 ? weighted / total : 0
    _ = bestValue
    return (dryOnly, wet, report)
}

func peakIndex(_ x: [Double]) -> Int {
    var index = 0
    var value = 0.0
    for i in x.indices where abs(x[i]) > value { value = abs(x[i]); index = i }
    return index
}

// MARK: - Measurement rows

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/tmp/dsp-harness"
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

struct MetricRow {
    var dataset = ""
    var algorithm = ""
    var signal = ""
    var param = ""
    var levelDBFS: Double? = nil
    var frequencyHz: Double? = nil
    var declaredLatency: Int? = nil
    var dryGroupDelay: Double? = nil
    var wetGroupDelay: Double? = nil
    var wetMinusDryMS: Double? = nil
    var inPeakDBFS: Double? = nil
    var outPeakDBFS: Double? = nil
    var inRMSDBFS: Double? = nil
    var outRMSDBFS: Double? = nil
    var totalGainDB: Double? = nil
    var fundamentalDB: Double? = nil
    var h2DBC: Double? = nil
    var h3DBC: Double? = nil
    var h4DBC: Double? = nil
    var h5DBC: Double? = nil
    var thdDB: Double? = nil
    var imdDifferenceDBC: Double? = nil
    var imdSumDBC: Double? = nil
    var imd2f1Minusf2DBC: Double? = nil
    var imd2f2Minusf1DBC: Double? = nil
    var alias8to16kDBC: Double? = nil
    var hf16to20kDBC: Double? = nil
    var wetRMSDBFS: Double? = nil
}

let columns = ["dataset", "algorithm", "signal", "param", "level_dbfs", "freq_hz",
               "declared_latency", "dry_group_delay_samples", "wet_group_delay_samples",
               "wet_minus_dry_ms", "in_peak_dbfs", "out_peak_dbfs", "in_rms_dbfs",
               "out_rms_dbfs", "total_gain_db", "fund_db", "h2_dbc", "h3_dbc", "h4_dbc",
               "h5_dbc", "thd_db", "imd_diff_dbc", "imd_sum_dbc", "imd_2f1_f2_dbc",
               "imd_2f2_f1_dbc", "alias_8_16k_dbc", "hf_16_20k_dbc", "wet_rms_dbfs"]

func text(_ value: Double?, digits: Int = 2) -> String {
    guard let value, value.isFinite else { return "" }
    return String(format: "%.\(digits)f", value)
}

func serialize(_ row: MetricRow) -> String {
    let fields = [
        row.dataset, row.algorithm, row.signal, row.param,
        row.levelDBFS.map { String(Int($0.rounded())) } ?? "",
        row.frequencyHz.map { String(Int($0.rounded())) } ?? "",
        row.declaredLatency.map(String.init) ?? "",
        text(row.dryGroupDelay, digits: 1), text(row.wetGroupDelay, digits: 1),
        text(row.wetMinusDryMS, digits: 3), text(row.inPeakDBFS), text(row.outPeakDBFS),
        text(row.inRMSDBFS), text(row.outRMSDBFS), text(row.totalGainDB),
        text(row.fundamentalDB), text(row.h2DBC), text(row.h3DBC), text(row.h4DBC),
        text(row.h5DBC), text(row.thdDB), text(row.imdDifferenceDBC), text(row.imdSumDBC),
        text(row.imd2f1Minusf2DBC), text(row.imd2f2Minusf1DBC), text(row.alias8to16kDBC),
        text(row.hf16to20kDBC), text(row.wetRMSDBFS),
    ]
    return fields.joined(separator: ",") + "\n"
}

var csv = columns.joined(separator: ",") + "\n"
var rows: [MetricRow] = []

let sampleRate = 48_000.0

// 1. Dry/wet alignment. The wet path is not a linear filter: its output at
// k*f is generated from input at f, so an impulse-response group delay at the
// same frequency is meaningless. Two measurements that do apply:
//  - envelope onset lag: a 50 Hz note with an 8 ms attack, dry envelope
//    versus the harmonic-band envelope (the perceived transient smear);
//  - steady-state phase lag of the k-th harmonic relative to the dry
//    fundamental, unwrapped using the envelope lag.
func toneComplex(_ x: [Double], sampleRate: Double, frequency: Double,
                 from: Int, to: Int) -> (re: Double, im: Double) {
    let w = 2 * Double.pi * frequency / sampleRate
    var re = 0.0
    var im = 0.0
    var dw = 0.0
    var windowSum = 0.0
    let n = to - from
    let step = 2 * Double.pi / Double(max(1, n - 1))
    for i in 0..<n {
        let win = 0.5 - 0.5 * cos(dw)
        dw += step
        windowSum += win
        let phase = w * Double(from + i)
        re += x[from + i] * win * cos(phase)
        im -= x[from + i] * win * sin(phase)
    }
    guard windowSum > 0 else { return (0, 0) }
    return (2 * re / windowSum, 2 * im / windowSum)
}

func envelope(_ x: [Double], sampleRate: Double, attackMs: Double = 1.0) -> [Double] {
    let coefficient = 1 - exp(-1 / (attackMs * 1e-3 * sampleRate))
    var out = [Double](repeating: 0, count: x.count)
    var state = 0.0
    for i in x.indices {
        state += (abs(x[i]) - state) * coefficient
        out[i] = state
    }
    return out
}

func highPassed(_ x: [Double], sampleRate: Double, frequency: Double) -> [Double] {
    guard let first = DSPFilterDesign.section(.highPass, frequencyHz: frequency,
                                              sampleRate: sampleRate,
                                              q: DSPFilterDesign.fourthOrderQs[0]),
          let second = DSPFilterDesign.section(.highPass, frequencyHz: frequency,
                                               sampleRate: sampleRate,
                                               q: DSPFilterDesign.fourthOrderQs[1]) else { return x }
    var cascade = DSPBiquadCascade([first, second])
    return x.map { cascade.process($0) }
}

/// Pull a rendered block back by `frames`, mirroring the renderer's lookahead
/// compensation, so it can be compared with its own input.
func compensated(_ x: [Double], frames: Int) -> [Double] {
    guard frames > 0, frames < x.count else { return x }
    var out = Array(x[frames...])
    out.append(contentsOf: [Double](repeating: 0, count: frames))
    return out
}

func crossingIndex(_ values: [Double], threshold: Double, from: Int) -> Int {
    var index = from
    while index < values.count {
        if values[index] >= threshold { return index }
        index += 1
    }
    return values.count - 1
}

struct AlignmentReport {
    var declared = 0
    var dryCentroid = 0.0
    var envelopeLag = 0.0
    var phaseLag = 0.0
    var order = 2
    var harmonicDBC = 0.0
}

func alignment(_ algorithm: Algorithm, frequency: Double, retainsRealBass: Bool,
               cutoff: Double) -> AlignmentReport {
    let duration = 1.6
    let start = Int(0.2 * sampleRate)
    let count = Int(duration * sampleRate)
    var input = [Double](repeating: 0, count: count)
    let attack = Int(0.008 * sampleRate)
    for i in 0..<count {
        guard i >= start else { continue }
        let ramp = i - start < attack
            ? 0.5 - 0.5 * cos(Double.pi * Double(i - start) / Double(attack))
            : 1.0
        input[i] = 0.2 * ramp * sin(2 * Double.pi * frequency * Double(i - start) / sampleRate)
    }
    let declared = algorithm == .classic
        ? makeClassic(sampleRate: sampleRate, cutoff: cutoff, retainsRealBass: retainsRealBass).latencyFrames
        : makeHybrid(sampleRate: sampleRate, cutoff: cutoff, retainsRealBass: retainsRealBass).latencyFrames
    let full = compensated(render(algorithm, input, sampleRate: sampleRate, cutoff: cutoff,
                                  retainsRealBass: retainsRealBass), frames: declared)
    let dry = render(algorithm, input, sampleRate: sampleRate, intensity: 0,
                     cutoff: cutoff, retainsRealBass: retainsRealBass)
    var wet = [Double](repeating: 0, count: count)
    for i in 0..<count { wet[i] = full[i] - dry[i] }

    // Dry envelope and harmonic-band envelope.
    let dryEnvelope = envelope(dry, sampleRate: sampleRate)
    let wetEnvelope = envelope(highPassed(wet, sampleRate: sampleRate, frequency: 1.4 * frequency),
                               sampleRate: sampleRate)
    let searchEnd = min(count, start + Int(0.4 * sampleRate))
    var dryMax = 0.0
    var wetMax = 0.0
    for i in start..<searchEnd {
        dryMax = max(dryMax, dryEnvelope[i])
        wetMax = max(wetMax, wetEnvelope[i])
    }
    let dryCross = crossingIndex(dryEnvelope, threshold: 0.5 * dryMax, from: start)
    let wetCross = crossingIndex(wetEnvelope, threshold: 0.5 * wetMax, from: start)
    let envelopeLag = Double(wetCross - dryCross) / sampleRate

    // Steady-state harmonic phase, unwrapped to the envelope estimate.
    let from = start + Int(0.7 * sampleRate)
    let to = start + Int(1.3 * sampleRate)
    let dryTone = toneComplex(dry, sampleRate: sampleRate, frequency: frequency, from: from, to: to)
    let dryPhase = atan2(dryTone.im, dryTone.re)
    var bestOrder = 2
    var bestAmplitude = 0.0
    var phaseLag = envelopeLag
    for order in [2, 3] {
        let harmonic = toneComplex(wet, sampleRate: sampleRate, frequency: frequency * Double(order),
                                   from: from, to: to)
        let amplitude = hypot(harmonic.re, harmonic.im)
        if amplitude > bestAmplitude {
            bestAmplitude = amplitude
            bestOrder = order
        }
        let wetPhase = atan2(harmonic.im, harmonic.re)
        let omega = 2 * Double.pi * frequency
        var lag = (dryPhase - wetPhase / Double(order)) / omega
        let ambiguity = 1.0 / (Double(order) * frequency)
        while lag - envelopeLag > ambiguity / 2 { lag -= ambiguity }
        while envelopeLag - lag > ambiguity / 2 { lag += ambiguity }
        if order == bestOrder { phaseLag = lag }
    }
    // Re-run the branch selection now that the dominant order is known.
    let dominant = toneComplex(wet, sampleRate: sampleRate,
                               frequency: frequency * Double(bestOrder), from: from, to: to)
    let dominantPhase = atan2(dominant.im, dominant.re)
    let omega = 2 * Double.pi * frequency
    var lag = (dryPhase - dominantPhase / Double(bestOrder)) / omega
    let ambiguity = 1.0 / (Double(bestOrder) * frequency)
    while lag - envelopeLag > ambiguity / 2 { lag -= ambiguity }
    while envelopeLag - lag > ambiguity / 2 { lag += ambiguity }
    phaseLag = lag

    // Dry path centroid from the impulse response.
    let impulseCount = 1 << 14
    var impulse = [Double](repeating: 0, count: impulseCount)
    let position = 2_000
    impulse[position] = 0.5
    let dryImpulse = render(algorithm, impulse, sampleRate: sampleRate, intensity: 0,
                            cutoff: cutoff, retainsRealBass: retainsRealBass)
    var weighted = 0.0
    var total = 0.0
    for i in position..<impulseCount {
        let energy = dryImpulse[i] * dryImpulse[i]
        weighted += energy * Double(i - position)
        total += energy
    }
    let centroid = total > 0 ? weighted / total : 0
    let referenceAmplitude = max(1e-12, toneAmplitude(input, sampleRate: sampleRate,
                                                       frequency: frequency, from: from, to: to))
    let harmonicDBC = db(bestAmplitude / referenceAmplitude)
    return AlignmentReport(declared: declared, dryCentroid: centroid,
                           envelopeLag: envelopeLag, phaseLag: phaseLag, order: bestOrder,
                           harmonicDBC: harmonicDBC)
}

for algorithm in Algorithm.allCases {
    for (retains, label, cutoff) in [(false, "speakers", 80.0), (true, "headphones", 50.0)] {
        for frequency in [40.0, 50.0, 60.0, 80.0] {
            let report = alignment(algorithm, frequency: frequency, retainsRealBass: retains,
                                   cutoff: cutoff)
            var row = MetricRow()
            row.dataset = "alignment"
            row.algorithm = algorithm.rawValue
            row.signal = "noteOnset"
            row.param = label
            row.frequencyHz = frequency
            row.declaredLatency = report.declared
            row.dryGroupDelay = report.dryCentroid
            row.wetGroupDelay = report.phaseLag * sampleRate
            row.wetMinusDryMS = report.envelopeLag * 1_000
            rows.append(row)
            let valid = report.harmonicDBC > -45
            print("alignment \(algorithm.rawValue) \(label) f=\(Int(frequency)): "
                + "declared=\(report.declared) dryCentroid=\(text(report.dryCentroid, digits: 0)) "
                + "envelopeLag=\(text(report.envelopeLag * 1_000, digits: 2)) ms "
                + "phaseLag(H\(report.order))=\(text(report.phaseLag * 1_000, digits: 2)) ms "
                + "harmonic=\(text(report.harmonicDBC, digits: 1)) dBc\(valid ? "" : " (noise floor)")")
        }
    }
}

// 2. Single tones at several levels: harmonics, THD, high-band residue.
let levels: [Double] = [-30, -20, -10, -6, -1]
let toneFreqs: [Double] = [40, 50, 60]
var slopeSamples: [String: [(level: Double, gain: Double)]] = [:]
for algorithm in Algorithm.allCases {
    for frequency in toneFreqs {
        for level in levels {
            let seconds = 3.0
            let input = tone(frequency: frequency, dbfs: level, seconds: seconds, sampleRate: sampleRate)
            let output = render(algorithm, input, sampleRate: sampleRate)
            let latency = declaredLatency(algorithm, sampleRate: sampleRate)
            let shifted = compensated(output, frames: latency)
            let dry = render(algorithm, input, sampleRate: sampleRate, intensity: 0)
            let from = Int(0.6 * sampleRate)
            let to = Int(2.8 * sampleRate)
            let reference = toneAmplitude(input, sampleRate: sampleRate, frequency: frequency,
                                          from: from, to: to)
            let fundamental = toneAmplitude(output, sampleRate: sampleRate, frequency: frequency,
                                            from: from, to: to)
            var harmonicPower = 0.0
            var harmonics: [Double] = []
            for order in 2...6 {
                let amplitude = toneAmplitude(output, sampleRate: sampleRate,
                                              frequency: frequency * Double(order),
                                              from: from, to: to)
                harmonics.append(db(amplitude / reference))
                harmonicPower += amplitude * amplitude
            }
            var wet = [Double](repeating: 0, count: output.count)
            for i in output.indices { wet[i] = shifted[i] - dry[i] }
            var row = MetricRow()
            row.dataset = "tone"
            row.algorithm = algorithm.rawValue
            row.signal = "sine"
            row.param = "default"
            row.levelDBFS = level
            row.frequencyHz = frequency
            row.inPeakDBFS = peakDB(input[from..<to])
            row.outPeakDBFS = peakDB(output[from..<to])
            row.inRMSDBFS = rmsDB(input[from..<to])
            row.outRMSDBFS = rmsDB(output[from..<to])
            row.totalGainDB = row.outRMSDBFS! - row.inRMSDBFS!
            row.fundamentalDB = db(fundamental / reference)
            row.h2DBC = harmonics[0]
            row.h3DBC = harmonics[1]
            row.h4DBC = harmonics[2]
            row.h5DBC = harmonics[3]
            row.thdDB = db(sqrt(harmonicPower) / reference)
            row.alias8to16kDBC = bandRatioDB(Array(output[from..<to]), sampleRate: sampleRate,
                                             band: 8_000...16_000,
                                             referenceBand: (frequency - 5)...(frequency + 5))
            row.hf16to20kDBC = bandRatioDB(Array(output[from..<to]), sampleRate: sampleRate,
                                           band: 16_000...20_000,
                                           referenceBand: (frequency - 5)...(frequency + 5))
            row.wetRMSDBFS = rmsDB(wet[from..<to])
            rows.append(row)
            slopeSamples["\(algorithm.rawValue)@\(Int(frequency))", default: []]
                .append((level, row.totalGainDB!))
        }
    }
}

// 3. Two-tone intermodulation: 45 + 60 Hz, each at -12 dBFS.
do {
    let frequency1 = 45.0
    let frequency2 = 60.0
    let input = twoTone(frequency1, frequency2, perToneDBFS: -12, seconds: 4, sampleRate: sampleRate)
    let from = Int(0.6 * sampleRate)
    let to = Int(3.8 * sampleRate)
    let reference = toneAmplitude(input, sampleRate: sampleRate, frequency: frequency1,
                                  from: from, to: to)
    for algorithm in Algorithm.allCases {
        let output = render(algorithm, input, sampleRate: sampleRate)
        let latency = declaredLatency(algorithm, sampleRate: sampleRate)
        let shifted = compensated(output, frames: latency)
        let dry = render(algorithm, input, sampleRate: sampleRate, intensity: 0)
        func level(_ f: Double) -> Double {
            db(toneAmplitude(output, sampleRate: sampleRate, frequency: f, from: from, to: to) / reference)
        }
        var wet = [Double](repeating: 0, count: output.count)
        for i in output.indices { wet[i] = shifted[i] - dry[i] }
        var row = MetricRow()
        row.dataset = "twoTone"
        row.algorithm = algorithm.rawValue
        row.signal = "45+60"
        row.param = "default"
        row.levelDBFS = -12
        row.frequencyHz = 45
        row.inPeakDBFS = peakDB(input[from..<to])
        row.outPeakDBFS = peakDB(output[from..<to])
        row.inRMSDBFS = rmsDB(input[from..<to])
        row.outRMSDBFS = rmsDB(output[from..<to])
        row.totalGainDB = row.outRMSDBFS! - row.inRMSDBFS!
        row.h2DBC = level(90)
        row.h3DBC = level(135)
        row.imdDifferenceDBC = level(15)
        row.imdSumDBC = level(105)
        row.imd2f1Minusf2DBC = level(30)
        row.imd2f2Minusf1DBC = level(75)
        row.alias8to16kDBC = bandRatioDB(Array(output[from..<to]), sampleRate: sampleRate,
                                         band: 8_000...16_000, referenceBand: 40...65)
        row.hf16to20kDBC = bandRatioDB(Array(output[from..<to]), sampleRate: sampleRate,
                                       band: 16_000...20_000, referenceBand: 40...65)
        row.wetRMSDBFS = rmsDB(wet[from..<to])
        rows.append(row)
        print("twoTone \(algorithm.rawValue): sum105=\(text(row.imdSumDBC)) "
            + "diff15=\(text(row.imdDifferenceDBC)) h2_90=\(text(row.h2DBC)) "
            + "h3_135=\(text(row.h3DBC)) 2f1-f2=\(text(row.imd2f1Minusf2DBC))")
    }
}

// 4. 40 Hz drum hits: transient residue and peak.
do {
    let input = drum(frequency: 40, peakDBFS: -6, seconds: 4.5, sampleRate: sampleRate)
    let from = Int(0.1 * sampleRate)
    let to = input.count
    for algorithm in Algorithm.allCases {
        let output = render(algorithm, input, sampleRate: sampleRate)
        var row = MetricRow()
        row.dataset = "drum"
        row.algorithm = algorithm.rawValue
        row.signal = "40Hz decay"
        row.param = "default"
        row.levelDBFS = -6
        row.frequencyHz = 40
        row.inPeakDBFS = peakDB(input[from..<to])
        row.outPeakDBFS = peakDB(output[from..<to])
        row.inRMSDBFS = rmsDB(input[from..<to])
        row.outRMSDBFS = rmsDB(output[from..<to])
        row.totalGainDB = row.outRMSDBFS! - row.inRMSDBFS!
        row.alias8to16kDBC = bandRMSDBFS(Array(output[from..<to]), sampleRate: sampleRate,
                                         band: 8_000...16_000)
            - bandRMSDBFS(Array(input[from..<to]), sampleRate: sampleRate, band: 8_000...16_000)
        row.hf16to20kDBC = bandRMSDBFS(Array(output[from..<to]), sampleRate: sampleRate,
                                       band: 16_000...20_000)
            - bandRMSDBFS(Array(input[from..<to]), sampleRate: sampleRate, band: 16_000...20_000)
        rows.append(row)
        print("drum \(algorithm.rawValue): peak=\(text(row.outPeakDBFS))")
    }
    var inputRow = MetricRow()
    inputRow.dataset = "drum"
    inputRow.algorithm = "none"
    inputRow.signal = "40Hz decay"
    inputRow.inPeakDBFS = peakDB(input[from..<to])
    inputRow.inRMSDBFS = rmsDB(input[from..<to])
    rows.append(inputRow)
}

// 5. Real music excerpt (44.1 kHz).
let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let musicPath = repoRoot.appendingPathComponent("kmgccc_player/Resources/Audio/youdowhat.wav").path
if let music = loadWAVFloatMono(musicPath) {
    let scale = 0.5 / max(peak(music.samples[...]), 1e-9)
    let input = music.samples.map { $0 * scale }
    let from = 0
    let to = input.count
    for algorithm in Algorithm.allCases {
        let output = render(algorithm, input, sampleRate: music.sampleRate)
        let latency = declaredLatency(algorithm, sampleRate: music.sampleRate)
        let shifted = compensated(output, frames: latency)
        let dry = render(algorithm, input, sampleRate: music.sampleRate, intensity: 0)
        var wet = [Double](repeating: 0, count: output.count)
        for i in output.indices { wet[i] = shifted[i] - dry[i] }
        var row = MetricRow()
        row.dataset = "music"
        row.algorithm = algorithm.rawValue
        row.signal = "youdowhat"
        row.param = "default"
        row.inPeakDBFS = peakDB(input[from..<to])
        row.outPeakDBFS = peakDB(output[from..<to])
        row.inRMSDBFS = rmsDB(input[from..<to])
        row.outRMSDBFS = rmsDB(output[from..<to])
        row.totalGainDB = row.outRMSDBFS! - row.inRMSDBFS!
        row.alias8to16kDBC = bandRMSDBFS(Array(output[from..<to]), sampleRate: music.sampleRate,
                                         band: 8_000...16_000)
            - bandRMSDBFS(Array(input[from..<to]), sampleRate: music.sampleRate, band: 8_000...16_000)
        row.hf16to20kDBC = bandRMSDBFS(Array(output[from..<to]), sampleRate: music.sampleRate,
                                       band: 16_000...20_000)
            - bandRMSDBFS(Array(input[from..<to]), sampleRate: music.sampleRate, band: 16_000...20_000)
        row.wetRMSDBFS = rmsDB(wet[from..<to])
        rows.append(row)
        print("music \(algorithm.rawValue): rms=\(text(row.outRMSDBFS)) "
            + "harmonicRMS=\(text(row.wetRMSDBFS))")
    }
} else {
    print("music excerpt not found at \(musicPath)")
}

// 6. Headphone target (retains the real bass) on a 50 Hz tone.
do {
    for algorithm in Algorithm.allCases {
        let input = tone(frequency: 50, dbfs: -10, seconds: 3, sampleRate: sampleRate)
        let output = render(algorithm, input, sampleRate: sampleRate, cutoff: 50, retainsRealBass: true)
        let dry = render(algorithm, input, sampleRate: sampleRate, intensity: 0,
                         cutoff: 50, retainsRealBass: true)
        let from = Int(0.6 * sampleRate)
        let to = Int(2.8 * sampleRate)
        let reference = toneAmplitude(input, sampleRate: sampleRate, frequency: 50, from: from, to: to)
        var wet = [Double](repeating: 0, count: output.count)
        for i in output.indices { wet[i] = output[i] - dry[i] }
        var row = MetricRow()
        row.dataset = "tone"
        row.algorithm = algorithm.rawValue
        row.signal = "sine"
        row.param = "headphones"
        row.levelDBFS = -10
        row.frequencyHz = 50
        row.outPeakDBFS = peakDB(output[from..<to])
        row.inPeakDBFS = peakDB(input[from..<to])
        row.inRMSDBFS = rmsDB(input[from..<to])
        row.outRMSDBFS = rmsDB(output[from..<to])
        row.totalGainDB = row.outRMSDBFS! - row.inRMSDBFS!
        row.fundamentalDB = db(toneAmplitude(output, sampleRate: sampleRate, frequency: 50,
                                             from: from, to: to) / reference)
        row.h2DBC = db(toneAmplitude(output, sampleRate: sampleRate, frequency: 100,
                                     from: from, to: to) / reference)
        row.h3DBC = db(toneAmplitude(output, sampleRate: sampleRate, frequency: 150,
                                     from: from, to: to) / reference)
        row.alias8to16kDBC = bandRatioDB(Array(output[from..<to]), sampleRate: sampleRate,
                                         band: 8_000...16_000, referenceBand: 45...55)
        row.hf16to20kDBC = bandRatioDB(Array(output[from..<to]), sampleRate: sampleRate,
                                       band: 16_000...20_000, referenceBand: 45...55)
        row.wetRMSDBFS = rmsDB(wet[from..<to])
        rows.append(row)
    }
}

// Level tracking: slope of output RMS against input level, and the worst
// deviation from a perfect 1:1 transfer over -30..-6 dBFS.
for (key, points) in slopeSamples.sorted(by: { $0.key < $1.key }) {
    let usable = points.filter { $0.level <= -6 }
    guard usable.count >= 2 else { continue }
    let meanLevel = usable.map(\.level).reduce(0, +) / Double(usable.count)
    let meanGain = usable.map(\.gain).reduce(0, +) / Double(usable.count)
    var numerator = 0.0
    var denominator = 0.0
    for point in usable {
        numerator += (point.level - meanLevel) * (point.gain - meanGain)
        denominator += (point.level - meanLevel) * (point.level - meanLevel)
    }
    let slope = denominator > 0 ? numerator / denominator : 0
    let worst = usable.map { abs($0.gain - meanGain) }.max() ?? 0
    print("levelTracking \(key): slope=\(text(slope, digits: 3)) dB/dB "
        + "worst_gain_deviation=\(text(worst, digits: 2)) dB")
}

// MARK: - Listening files (RMS aligned)

func rmsAligned(_ x: [Double], targetDBFS: Double, peakCeilingDBFS: Double = -1) -> [Double] {
    let current = rmsDB(x[...])
    var gain = pow(10, (targetDBFS - current) / 20)
    let resultingPeak = peakDB(x[...]) + 20 * log10(gain)
    if resultingPeak > peakCeilingDBFS {
        gain *= pow(10, (peakCeilingDBFS - resultingPeak) / 20)
    }
    return x.map { $0 * gain }
}

func reportFile(_ name: String, _ samples: [Double], sampleRate: Double) {
    print("wav \(name): rms=\(text(rmsDB(samples[...]))) peak=\(text(peakDB(samples[...]))) "
        + "seconds=\(text(Double(samples.count) / sampleRate, digits: 2))")
}

func declaredLatency(_ algorithm: Algorithm, sampleRate: Double, cutoff: Double = 80,
                     retainsRealBass: Bool = false) -> Int {
    switch algorithm {
    case .classic:
        return makeClassic(sampleRate: sampleRate, cutoff: cutoff,
                           retainsRealBass: retainsRealBass).latencyFrames
    case .hybrid:
        return makeHybrid(sampleRate: sampleRate, cutoff: cutoff,
                          retainsRealBass: retainsRealBass).latencyFrames
    }
}

/// Render and pull the output back by the declared latency, the way the
/// renderer's lookahead does, so the listening files start together.
func renderAligned(_ algorithm: Algorithm, input: [Double], sampleRate: Double) -> [Double] {
    let output = render(algorithm, input, sampleRate: sampleRate)
    let latency = declaredLatency(algorithm, sampleRate: sampleRate)
    guard latency > 0, latency < output.count else { return output }
    var aligned = Array(output[latency...])
    aligned.append(contentsOf: [Double](repeating: 0, count: latency))
    return aligned
}

let wavDir = outDir + "/wav"
try? FileManager.default.createDirectory(atPath: wavDir, withIntermediateDirectories: true)

do {
    let input = musicBed(seconds: 6, sampleRate: sampleRate)
    let trimmed = Array(input[0..<input.count])
    let dryWAV = rmsAligned(trimmed, targetDBFS: -18)
    reportFile("synth_dry", dryWAV, sampleRate: sampleRate)
    writeWAV24(dryWAV, sampleRate: sampleRate, to: wavDir + "/synth_dry.wav")
    for algorithm in Algorithm.allCases {
        let raw = render(algorithm, trimmed, sampleRate: sampleRate)
        let latency = declaredLatency(algorithm, sampleRate: sampleRate)
        let aligned = compensated(raw, frames: latency)
        let dry = render(algorithm, trimmed, sampleRate: sampleRate, intensity: 0)
        var wet = [Double](repeating: 0, count: trimmed.count)
        for i in trimmed.indices { wet[i] = aligned[i] - dry[i] }
        print("synth \(algorithm.rawValue): full=\(text(rmsDB(raw[...]))) "
            + "dry=\(text(rmsDB(dry[...]))) wet=\(text(rmsDB(wet[...])))")
        let wav = rmsAligned(aligned, targetDBFS: -18)
        reportFile("synth_\(algorithm.rawValue)", wav, sampleRate: sampleRate)
        writeWAV24(wav, sampleRate: sampleRate,
                        to: wavDir + "/synth_\(algorithm.rawValue).wav")
    }
}

if let music = loadWAVFloatMono(musicPath) {
    let scale = 0.5 / max(peak(music.samples[...]), 1e-9)
    let input = music.samples.map { $0 * scale }
    let musicDry = rmsAligned(input, targetDBFS: -18)
    reportFile("music_dry", musicDry, sampleRate: music.sampleRate)
    writeWAV24(musicDry, sampleRate: music.sampleRate,
                    to: wavDir + "/music_dry.wav")
    for algorithm in Algorithm.allCases {
        let output = renderAligned(algorithm, input: input, sampleRate: music.sampleRate)
        let wav = rmsAligned(output, targetDBFS: -18)
        reportFile("music_\(algorithm.rawValue)", wav, sampleRate: music.sampleRate)
        writeWAV24(wav, sampleRate: music.sampleRate,
                        to: wavDir + "/music_\(algorithm.rawValue).wav")
    }
}

// Measurement self-check: a 10 kHz sine at -20 dBFS peak must read about
// -23.01 dBFS RMS in the 8-16 kHz band.
do {
    let check = tone(frequency: 10_000, dbfs: -20, seconds: 2, sampleRate: sampleRate)
    let measured = bandRMSDBFS(Array(check[0..<(1 << 16)]), sampleRate: sampleRate, band: 8_000...16_000)
    print("selfcheck band RMS: measured=\(text(measured)) expected=-23.01")
}

for row in rows { csv += serialize(row) }
let csvPath = outDir + "/metrics.csv"
try? csv.write(toFile: csvPath, atomically: true, encoding: .utf8)
print("wrote \(csvPath)")
print("wrote WAVs under \(wavDir)")
