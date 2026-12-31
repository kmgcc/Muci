import Accelerate
import Foundation

/// 90° phase-splitting allpass network yielding an analytic pair (re + j·im).
nonisolated struct DSPQuadratureNetwork: Sendable {
    private static let laggingCorners = [1.423, 7.784, 43.842, 209.892, 990.936]
    private static let leadingCorners = [3.485, 19.237, 96.719, 480.311, 2382.655]

    private var lagCoeffs: [Double]
    private var leadCoeffs: [Double]
    private var lagX: [Double]
    private var lagY: [Double]
    private var leadX: [Double]
    private var leadY: [Double]

    var re: Double = 0
    var im: Double = 0

    init(sampleRate: Double) {
        func coeff(_ corner: Double) -> Double {
            let t = Double.pi * corner / sampleRate
            return (t - 1.0) / (t + 1.0)
        }
        self.lagCoeffs = Self.laggingCorners.map(coeff)
        self.leadCoeffs = Self.leadingCorners.map(coeff)
        let n = Self.laggingCorners.count
        self.lagX = Array(repeating: 0, count: n)
        self.lagY = Array(repeating: 0, count: n)
        self.leadX = Array(repeating: 0, count: n)
        self.leadY = Array(repeating: 0, count: n)
    }

    @inline(__always)
    mutating func process(_ x: Double) {
        var a = x
        var b = x
        let n = lagCoeffs.count
        for i in 0..<n {
            let c = lagCoeffs[i]
            let y = c * a + lagX[i] - c * lagY[i]
            lagX[i] = a
            lagY[i] = y
            a = y
        }
        for i in 0..<n {
            let c = leadCoeffs[i]
            let y = c * b + leadX[i] - c * leadY[i]
            leadX[i] = b
            leadY[i] = y
            b = y
        }
        self.re = a
        self.im = -b
    }

    mutating func reset() {
        for i in lagX.indices { lagX[i] = 0; lagY[i] = 0 }
        for i in leadX.indices { leadX[i] = 0; leadY[i] = 0 }
        re = 0
        im = 0
    }

    mutating func copyState(from source: DSPQuadratureNetwork) {
        lagX = source.lagX
        lagY = source.lagY
        leadX = source.leadX
        leadY = source.leadY
        re = source.re
        im = source.im
    }

    /// Group delay of one allpass branch, in samples. Both branches carry the
    /// common phase of the analytic pair.
    static func branchGroupDelaySamples(corners: [Double], frequencyHz: Double,
                                        sampleRate: Double) -> Double {
        let omega = 2 * Double.pi * frequencyHz / sampleRate
        let cosine = cos(omega)
        var total = 0.0
        for corner in corners {
            let t = tan(Double.pi * corner / sampleRate)
            let c = (t - 1) / (t + 1)
            total += (1 - c * c) / (1 + 2 * c * cosine + c * c)
        }
        return total
    }

    static func groupDelaySamples(frequencyHz: Double, sampleRate: Double) -> Double {
        let lag = branchGroupDelaySamples(corners: laggingCorners, frequencyHz: frequencyHz,
                                          sampleRate: sampleRate)
        let lead = branchGroupDelaySamples(corners: leadingCorners, frequencyHz: frequencyHz,
                                           sampleRate: sampleRate)
        return 0.5 * (lag + lead)
    }
}

/// ISO 226:2003 equal-loudness contour calculations.
nonisolated enum DSPISOLoudness {
    static let frequencies = [20.0, 25.0, 31.5, 40.0, 50.0, 63.0, 80.0, 100.0, 125.0, 160.0, 200.0, 250.0, 315.0, 400.0, 500.0, 630.0, 800.0, 1000.0]
    static let af = [0.532, 0.506, 0.480, 0.455, 0.432, 0.409, 0.387, 0.367, 0.349, 0.330, 0.315, 0.301, 0.288, 0.276, 0.267, 0.259, 0.253, 0.250]
    static let lu = [-31.6, -27.2, -23.0, -19.1, -15.9, -13.0, -10.3, -8.1, -6.2, -4.5, -3.1, -2.0, -1.1, -0.4, 0.0, 0.3, 0.5, 0.0]
    static let tf = [78.5, 68.7, 59.5, 51.1, 44.0, 37.5, 31.5, 26.5, 22.1, 17.9, 14.4, 11.4, 8.6, 6.2, 4.4, 3.0, 2.2, 2.4]

    static func params(frequency: Double) -> (af: Double, lu: Double, tf: Double) {
        let f = min(max(frequency, frequencies[0]), frequencies.last!)
        let x = log(f)
        var i = 0
        while i < frequencies.count - 2 && log(frequencies[i + 1]) < x { i += 1 }
        let x0 = log(frequencies[i])
        let x1 = log(frequencies[i + 1])
        let t = (x - x0) / (x1 - x0)
        return (
            af: af[i] + (af[i + 1] - af[i]) * t,
            lu: lu[i] + (lu[i + 1] - lu[i]) * t,
            tf: tf[i] + (tf[i + 1] - tf[i]) * t
        )
    }

    static func splForPhon(frequency: Double, phon: Double) -> Double {
        let p = params(frequency: frequency)
        let term1 = 4.47e-3 * (pow(10.0, 0.025 * phon) - 1.15)
        let term2 = pow(0.4 * pow(10.0, (p.tf + p.lu) / 10.0 - 9.0), p.af)
        let afVal = max(1e-12, term1 + term2)
        return (10.0 / p.af) * log10(afVal) - p.lu + 94.0
    }

    static func phonForSpl(frequency: Double, spl: Double) -> Double {
        var lo = -10.0, hi = 130.0
        for _ in 0..<50 {
            let mid = 0.5 * (lo + hi)
            if splForPhon(frequency: frequency, phon: mid) < spl {
                lo = mid
            } else {
                hi = mid
            }
        }
        return 0.5 * (lo + hi)
    }

    static func equalLoudnessShiftDB(f0: Double, fh: Double, spl: Double) -> Double {
        let phon = phonForSpl(frequency: f0, spl: spl)
        return splForPhon(frequency: fh, phon: phon) - spl
    }
}

/// Fits fixed-corner low shelves + broadband gain to a target frequency curve using damped Gauss-Newton.
nonisolated func fitPreEQShelves(
    sampleRate: Double,
    grid: [Double],
    wantDB: [Double],
    corners: [Double]
) -> (sections: [DSPBiquadCoefficients], offsetDB: Double) {
    guard !corners.isEmpty else {
        let avgOffset = wantDB.isEmpty ? 0.0 : wantDB.reduce(0.0, +) / Double(wantDB.count)
        return ([], avgOffset)
    }

    let pCount = corners.count + 1
    var gains = Array(repeating: 0.0, count: corners.count)
    var offset = 0.0

    func shelvesDB(currentGains: [Double], freq: Double) -> Double {
        var sum = 0.0
        for i in corners.indices {
            if currentGains[i] != 0,
               let sec = DSPFilterDesign.section(.lowShelf, frequencyHz: corners[i], sampleRate: sampleRate, q: 1.0, gainDB: currentGains[i]) {
                let resp = dspBiquadResponse(sections: [sec], frequencyHz: freq, sampleRate: sampleRate)
                sum += 20.0 * log10(max(1e-6, hypot(resp.re, resp.im)))
            }
        }
        return sum
    }

    for _ in 0..<10 {
        let base = grid.map { shelvesDB(currentGains: gains, freq: $0) }
        let r = grid.indices.map { wantDB[$0] - base[$0] - offset }

        var jMat = Array(repeating: Array(repeating: 0.0, count: pCount), count: grid.count)
        for i in corners.indices {
            var gPerturb = gains
            gPerturb[i] += 0.5
            for j in grid.indices {
                jMat[j][i] = (shelvesDB(currentGains: gPerturb, freq: grid[j]) - base[j]) / 0.5
            }
        }
        for j in grid.indices {
            jMat[j][pCount - 1] = 1.0
        }

        var aMat = Array(repeating: Array(repeating: 0.0, count: pCount), count: pCount)
        var bVec = Array(repeating: 0.0, count: pCount)
        for j in grid.indices {
            for a in 0..<pCount {
                bVec[a] += jMat[j][a] * r[j]
                for c in 0..<pCount {
                    aMat[a][c] += jMat[j][a] * jMat[j][c]
                }
            }
        }
        for a in 0..<pCount {
            aMat[a][a] += 0.05
        }

        let d = solveLinearSystem4x4(A: aMat, b: bVec)
        for i in corners.indices {
            gains[i] = max(-12.0, min(24.0, gains[i] + d[i]))
        }
        offset += d[pCount - 1]
    }

    var sections: [DSPBiquadCoefficients] = []
    for i in corners.indices {
        if let sec = DSPFilterDesign.section(.lowShelf, frequencyHz: corners[i], sampleRate: sampleRate, q: 1.0, gainDB: gains[i]) {
            sections.append(sec)
        }
    }
    return (sections, offset)
}

nonisolated func solveLinearSystem4x4(A: [[Double]], b: [Double]) -> [Double] {
    let n = b.count
    var m = A.indices.map { A[$0] + [b[$0]] }
    for c in 0..<n {
        var p = c
        for r in (c + 1)..<n {
            if abs(m[r][c]) > abs(m[p][c]) { p = r }
        }
        m.swapAt(c, p)
        let d = abs(m[c][c]) > 1e-12 ? m[c][c] : 1e-12
        for r in (c + 1)..<n {
            let f = m[r][c] / d
            for k in c...n {
                m[r][k] -= f * m[c][k]
            }
        }
    }
    var x = Array(repeating: 0.0, count: n)
    for r in (0..<n).reversed() {
        var s = m[r][n]
        for k in (r + 1)..<n {
            s -= m[r][k] * x[k]
        }
        let d = abs(m[r][r]) > 1e-12 ? m[r][r] : 1e-12
        x[r] = s / d
    }
    return x
}

/// Classic virtual bass engine using quadrature analytic harmonics
/// with ISO 226 equal loudness matching.
///
/// Only odd orders are generated. A power of the analytic signal expands
/// into positive integer combinations of the input partials, so it makes
/// sum tones only; the quadratic term additionally puts f1+f2 straight into
/// the middle of the harmonic band (45+60 Hz produced a loud 105 Hz note),
/// while odd orders push every product to k*f1+(k-m)*f2, next to a real
/// harmonic. The dry path is delayed by the harmonics' own delay so both
/// paths start together; `latencyFrames` reports that delay.
nonisolated struct DSPClassicBassKernel: DSPBlockKernel {
    /// Bulk delay the dry path adds to meet the harmonics. The renderer
    /// compensates it from this declaration.
    let latencyFrames: Int
    /// Peak this configuration can add on top of a full-scale input, in dB.
    /// Computed from the actual filter responses instead of a fixed margin.
    let peakResponseDB: Double
    var stateBytes: Int {
        MemoryLayout<Self>.stride + dryDelay.reduce(0) { $0 + $1.storageBytes }
            + dryChannelIndex.count * MemoryLayout<Int>.stride
    }

    private let selectedChannels: [Int]
    /// Index of each channel in `selectedChannels`, or -1 when unselected.
    private let dryChannelIndex: [Int]
    private let sampleRate: Double
    private let retainsRealBass: Bool
    private let amountGain: Double
    private let outGain: Double

    // Filters
    private var floorHP: DSPBiquadCascade
    private var srcLP: DSPBiquadCascade
    private var dryHP: [DSPBiquadCascade]
    private var quad: DSPQuadratureNetwork
    private var eq: DSPBiquadCascade
    private var postHP: DSPBiquadCascade
    private var postLP: DSPBiquadCascade
    /// Dry-path delay, one line per channel.
    private var dryDelay: [DSPIntegerDelay]

    // Analytic generator weights and follower
    private let weights: [Double]
    private let K: Int
    private var follower: DSPPeakHoldFollower

    init?(
        format: DSPAudioFormat,
        selectedChannels mask: [Bool],
        parameters: DSPClassicBassParameters
    ) {
        let fs = format.sampleRate
        guard mask.count == format.channelCount, fs.isFinite, fs > 0 else { return nil }
        let selected = mask.indices.filter { mask[$0] }
        guard !selected.isEmpty else { return nil }
        selectedChannels = selected
        self.sampleRate = fs
        self.dryChannelIndex = (0..<format.channelCount).map { channel in
            selected.firstIndex(of: channel) ?? -1
        }

        let settings = parameters.resolved()
        let fc = max(40.0, min(160.0, settings.cutoffHz))
        let floorHz = max(20.0, min(45.0, fc * 0.7))
        self.retainsRealBass = settings.retainsRealBass

        // Intensity mapping: -12 dB ~ +12 dB (50% = 0 dB)
        if settings.intensity <= 0.001 {
            self.amountGain = 0.0
        } else {
            let intensityDB = -12.0 + 24.0 * settings.intensity
            self.amountGain = pow(10.0, intensityDB / 20.0)
        }

        // Floor highpass: 4th-order Butterworth at floorHz
        guard let fhp1 = DSPFilterDesign.section(.highPass, frequencyHz: floorHz, sampleRate: fs, q: DSPFilterDesign.fourthOrderQs[0]),
              let fhp2 = DSPFilterDesign.section(.highPass, frequencyHz: floorHz, sampleRate: fs, q: DSPFilterDesign.fourthOrderQs[1]) else { return nil }
        self.floorHP = DSPBiquadCascade([fhp1, fhp2])

        // Source lowpass: 4th-order Butterworth at 1.25 fc
        guard let slp1 = DSPFilterDesign.section(.lowPass, frequencyHz: 1.25 * fc, sampleRate: fs, q: DSPFilterDesign.fourthOrderQs[0]),
              let slp2 = DSPFilterDesign.section(.lowPass, frequencyHz: 1.25 * fc, sampleRate: fs, q: DSPFilterDesign.fourthOrderQs[1]) else { return nil }
        self.srcLP = DSPBiquadCascade([slp1, slp2])

        // Dry crossover highpass per channel (if not retaining real bass, 4th-order LR at 0.85 fc)
        var dryHPList: [DSPBiquadCascade] = []
        if !retainsRealBass {
            let xover = 0.85 * fc
            guard let dhp1 = DSPFilterDesign.section(.highPass, frequencyHz: xover, sampleRate: fs, q: DSPFilterDesign.butterworthQ),
                  let dhp2 = DSPFilterDesign.section(.highPass, frequencyHz: xover, sampleRate: fs, q: DSPFilterDesign.butterworthQ) else { return nil }
            for _ in selectedChannels {
                dryHPList.append(DSPBiquadCascade([dhp1, dhp2]))
            }
        }
        self.dryHP = dryHPList

        self.quad = DSPQuadratureNetwork(sampleRate: fs)

        // Post-highpass: 4th-order Butterworth at 0.6 fc. The fundamental is
        // already absent from the polynomial; the old 0.95 fc sixth-order
        // corner cut a note near fc/2's second harmonic by about 11 dB.
        let hpFc = 0.6 * fc
        guard let php1 = DSPFilterDesign.section(.highPass, frequencyHz: hpFc, sampleRate: fs, q: DSPFilterDesign.fourthOrderQs[0]),
              let php2 = DSPFilterDesign.section(.highPass, frequencyHz: hpFc, sampleRate: fs, q: DSPFilterDesign.fourthOrderQs[1]) else { return nil }
        let postHPCoeffs = [php1, php2]
        self.postHP = DSPBiquadCascade(postHPCoeffs)

        // Post-lowpass: 4th-order Butterworth tracking min(3 * fc, 480 Hz)
        let lpFc = min(3.0 * fc, 480.0)
        guard let plp1 = DSPFilterDesign.section(.lowPass, frequencyHz: lpFc, sampleRate: fs, q: DSPFilterDesign.fourthOrderQs[0]),
              let plp2 = DSPFilterDesign.section(.lowPass, frequencyHz: lpFc, sampleRate: fs, q: DSPFilterDesign.fourthOrderQs[1]) else { return nil }
        let postLPCoeffs = [plp1, plp2]
        self.postLP = DSPBiquadCascade(postLPCoeffs)

        // Odd harmonic series with a geometric order slope, normalized so
        // the harmonic sum peaks at exactly 1. That makes the added-bass
        // peak predictable: g * 1 * outGain * amountGain.
        let slopeDB = max(-20.0, min(-8.0, settings.impactDB))
        let rho = pow(10.0, slopeDB / 20.0)
        let maxK = max(3, min(11, Int(((1.25 * fc) / floorHz).rounded(.up)) + 2))
        self.K = maxK

        var w = Array(repeating: 0.0, count: maxK + 1)
        var sumW = 0.0
        var order = 3
        while order <= maxK {
            w[order] = pow(rho, Double(order - 3))
            sumW += w[order]
            order += 2
        }
        if sumW > 0 {
            for index in w.indices where w[index] > 0 { w[index] /= sumW }
        }
        self.weights = w

        // ISO 226 equal-loudness pre-EQ model fitting
        let postCoeffs = postHPCoeffs + postLPCoeffs
        let match = 0.25
        let loudnessRefDB = 84.0

        func modelAt(f0: Double) -> (powerDB: Double, targetDB: Double) {
            var pw = 0.0
            var fp = 0.0
            var order = 3
            while order <= maxK {
                let resp = dspBiquadResponse(sections: postCoeffs,
                                             frequencyHz: Double(order) * f0, sampleRate: fs)
                let m = w[order] * hypot(resp.re, resp.im)
                pw += m * m
                fp += m * m * Double(order) * f0
                order += 2
            }
            let safePw = max(pw, 1e-30)
            let shift = match * DSPISOLoudness.equalLoudnessShiftDB(f0: max(f0, 20.0), fh: fp / safePw, spl: loudnessRefDB)
            return (powerDB: 10.0 * log10(safePw), targetDB: shift)
        }

        let lo = 1.2 * floorHz
        let hi = 0.75 * fc
        var grid: [Double] = []
        if hi > lo {
            for i in 0..<32 {
                grid.append(lo * pow(hi / lo, Double(i) / 31.0))
            }
        } else {
            grid.append(sqrt(floorHz * fc))
        }

        let wantDB = grid.map { f -> Double in
            let m = modelAt(f0: f)
            return max(-9.0, min(4.5, m.targetDB - m.powerDB))
        }

        let corners = [2.0, 3.0, 4.0]
            .map { (0.8 * fc) / $0 }
            .filter { $0 > 0.75 * floorHz && hi > lo }

        let fit = fitPreEQShelves(sampleRate: fs, grid: grid, wantDB: wantDB, corners: corners)
        self.eq = DSPBiquadCascade(fit.sections)
        self.outGain = pow(10.0, fit.offsetDB / 20.0)

        // Hold across bass-note beating so normalization does not modulate
        // the analytic harmonics into difference tones.
        self.follower = DSPPeakHoldFollower(sampleRate: fs, holdMs: 80,
            releaseMs: 120, smoothMs: 15, nearPeak: 0.9, floor: 1e-9)

        // Dry/wet alignment. The harmonics arrive after the pre-filter and
        // quadrature delay plus the post-filter phase delay at the dominant
        // third order; the dry path is pure gain/HP, so it needs that delay
        // added. The reference is the musical bass range, not the cutoff, so
        // a 40-70 Hz note lines up where the effect is heard.
        let referenceHz = max(40.0, min(90.0, 0.75 * fc))
        let dominantOrder = 3
        let dryPhase = retainsRealBass
            ? 0
            : dspBiquadPhaseDelaySamples(sections: dryHP.first?.sections.map(\.coefficients) ?? [],
                                         frequencyHz: referenceHz, sampleRate: fs)
        let prePhase = dspBiquadPhaseDelaySamples(
            sections: floorHP.sections.map(\.coefficients) + srcLP.sections.map(\.coefficients)
                + eq.sections.map(\.coefficients),
            frequencyHz: referenceHz, sampleRate: fs)
        let postPhase = dspBiquadPhaseDelaySamples(sections: postHPCoeffs + postLPCoeffs,
                                                   frequencyHz: Double(dominantOrder) * referenceHz,
                                                   sampleRate: fs)
        let quadrature = DSPQuadratureNetwork.groupDelaySamples(frequencyHz: referenceHz, sampleRate: fs)
        let rawDelay = prePhase + quadrature + postPhase - dryPhase
        let delaySamples = amountGain > 0
            ? max(0, min(Int(0.2 * fs), Int(rawDelay.rounded())))
            : 0
        self.latencyFrames = delaySamples
        self.dryDelay = (0..<format.channelCount).map { _ in
            var line = DSPIntegerDelay(maxSamples: max(2, delaySamples + 1))
            line.setDelay(delaySamples)
            return line
        }

        // Static peak: the largest added-bass peak a full-scale sine can
        // make, from the same filter responses the renderer runs. This
        // replaces the fixed 0.57 of the amount gain.
        var wetPeak = 0.0
        let lowEdge = max(20.0, floorHz)
        let highEdge = max(lowEdge * 1.01, min(220.0, 2.0 * fc))
        for index in 0...16 {
            let f = lowEdge * pow(highEdge / lowEdge, Double(index) / 16)
            let preGain = dspBiquadMagnitude(
                sections: floorHP.sections.map(\.coefficients) + srcLP.sections.map(\.coefficients),
                frequencyHz: f, sampleRate: fs)
            let eqGain = dspBiquadMagnitude(sections: eq.sections.map(\.coefficients),
                                            frequencyHz: f, sampleRate: fs)
            var harmonics = 0.0
            var order = 3
            while order <= maxK {
                harmonics += w[order] * dspBiquadMagnitude(sections: postHPCoeffs + postLPCoeffs,
                                                           frequencyHz: Double(order) * f,
                                                           sampleRate: fs)
                order += 2
            }
            wetPeak = max(wetPeak, preGain * eqGain * harmonics * self.outGain * amountGain)
        }
        // A half-dB margin covers the filter transient on note starts; the
        // steady-state bound alone sat 0.04 dB under a hot 50 Hz sine.
        self.peakResponseDB = max(0, 20 * log10(1 + wetPeak) + 0.5)
    }

    mutating func process(_ samples: UnsafeMutablePointer<Double>, frames: Int, channels: Int) {
        guard amountGain > 0 || !retainsRealBass else { return }
        let count = selectedChannels.count
        let invCount = 1.0 / Double(count)

        for frame in 0..<frames {
            let base = frame * channels

            // 1. Mono bass extraction
            var mid = 0.0
            for i in 0..<count {
                mid += samples[base + selectedChannels[i]]
            }
            mid *= invCount

            let bass = floorHP.process(mid)
            let filtered = srcLP.process(bass)
            let eqBass = eq.process(filtered)

            // 2. 90° quadrature phase splitting
            quad.process(eqBass)
            let zr = quad.re
            let zi = quad.im
            let a = sqrt(zr * zr + zi * zi)
            let g = follower.process(a)

            // 3. Polynomial harmonic generation
            let ur = zr / g
            let ui = zi / g
            var pr = ur
            var pi = ui
            var acc = 0.0

            for k in 2...K {
                let nr = pr * ur - pi * ui
                pi = pr * ui + pi * ur
                pr = nr
                acc += weights[k] * pr
            }

            // 4. Keep the harmonic sum linear: saturating it again creates
            // difference tones, including the fundamental. The added-bass
            // peak control below supplies the output ceiling.
            let h = postLP.process(postHP.process(g * acc)) * outGain * amountGain

            // 5. Channel mixing. Every channel takes the node delay; the
            // selected ones also receive the harmonics. Without delaying the
            // untouched channels, the renderer's whole-block lookahead would
            // pull them ahead of the source by one latency.
            for channel in 0..<channels {
                let offset = base + channel
                let index = dryChannelIndex[channel]
                if index >= 0 {
                    let original = samples[offset]
                    let dry = retainsRealBass ? original : dryHP[index].process(original)
                    // The harmonics arrive after the analysis filters; the dry
                    // path is delayed by the same amount so the transient keeps
                    // its shape. latencyFrames reports the delay and the
                    // renderer reads that far ahead, so the chain stays aligned.
                    samples[offset] = dryDelay[channel].process(dry) + h
                } else {
                    samples[offset] = dryDelay[channel].process(samples[offset])
                }
            }
        }
    }

    func makeFreshState() -> DSPClassicBassKernel {
        var fresh = self
        fresh.reset()
        return fresh
    }

    mutating func copyState(from source: DSPClassicBassKernel) {
        floorHP.copyState(from: source.floorHP)
        srcLP.copyState(from: source.srcLP)
        if dryHP.count == source.dryHP.count {
            for i in dryHP.indices { dryHP[i].copyState(from: source.dryHP[i]) }
        }
        quad.copyState(from: source.quad)
        eq.copyState(from: source.eq)
        postHP.copyState(from: source.postHP)
        postLP.copyState(from: source.postLP)
        follower.copyState(from: source.follower)
        if dryDelay.count == source.dryDelay.count {
            for index in dryDelay.indices { dryDelay[index].copyState(from: source.dryDelay[index]) }
        }
    }

    mutating func reset() {
        floorHP.reset()
        srcLP.reset()
        for i in dryHP.indices { dryHP[i].reset() }
        quad.reset()
        eq.reset()
        postHP.reset()
        postLP.reset()
        follower.reset()
        for index in dryDelay.indices { dryDelay[index].reset() }
    }

    mutating func setProgramLevelOffset(dB offsetDB: Double) {
        // Analytic follower dynamically tracks level
    }

}
