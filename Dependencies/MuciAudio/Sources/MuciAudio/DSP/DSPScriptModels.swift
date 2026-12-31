import Foundation

public nonisolated struct DSPScriptParameter: Codable, Equatable, Sendable, Identifiable {
    public let name: String
    public let minValue: Double
    public let maxValue: Double
    public let defaultValue: Double

    public var id: String { name }
}

nonisolated enum DSPScriptUnaryOperation: Sendable {
    case negate
    case logicalNot
    case absolute
    case squareRoot
    case sine
    case cosine
    case tangentHyperbolic
    case exponential
    case logarithm
    case decibelsToGain
}

nonisolated enum DSPScriptBinaryOperation: Sendable {
    case add
    case subtract
    case multiply
    case divide
    case remainder
    case power
    case minimum
    case maximum
}

nonisolated enum DSPScriptComparisonOperation: Sendable {
    case lessThan
    case lessThanOrEqual
    case greaterThan
    case greaterThanOrEqual
    case equal
    case notEqual
}

nonisolated enum DSPScriptStateKind: Sendable {
    case variable
    case biquad
    case delay
    case smooth
}

nonisolated struct DSPScriptStateSlot: Sendable {
    let name: String?
    let kind: DSPScriptStateKind
    let offset: Int
    let length: Int
    let initialValue: Double
    let delayOrdinal: Int?
}

nonisolated enum DSPScriptOpcode: Sendable {
    case constant(destination: Int, value: Double)
    case input(destination: Int)
    case outputValue(destination: Int)
    case inputAt(destination: Int, channel: Int)
    case channel(destination: Int)
    case channels(destination: Int)
    case sampleRate(destination: Int)
    case parameter(destination: Int, index: Int)
    case loadState(destination: Int, slot: Int)
    case storeState(slot: Int, source: Int)
    case unary(destination: Int, operation: DSPScriptUnaryOperation, source: Int)
    case binary(
        destination: Int,
        operation: DSPScriptBinaryOperation,
        left: Int,
        right: Int
    )
    case compare(
        destination: Int,
        operation: DSPScriptComparisonOperation,
        left: Int,
        right: Int
    )
    case select(destination: Int, condition: Int, whenTrue: Int, whenFalse: Int)
    case copy(destination: Int, source: Int)
    case jumpIfFalse(condition: Int, target: Int)
    case jump(target: Int)
    case mix(destination: Int, dry: Int, wet: Int, amount: Int)
    case biquad(
        destination: Int,
        input: Int,
        coefficients: [Double],
        stateSlot: Int
    )
    case delay(destination: Int, input: Int, stateSlot: Int)
    case smooth(destination: Int, input: Int, coefficient: Int, stateSlot: Int)
    case output(source: Int)
}

nonisolated struct DSPScriptInstruction: Sendable {
    let opcode: DSPScriptOpcode
    let line: Int
    let column: Int
    let weight: Int
}

/// Immutable, format-bound compiler output. State layout and bytecode are kept
/// internal; reflected fields are stable for the editor and control APIs.
public nonisolated struct DSPScriptProgram: Sendable {
    public let sourceHash: String
    public let languageVersion: Int
    public let parameters: [DSPScriptParameter]
    public let parameterValues: [String: Double]
    public let format: DSPAudioFormat
    public let latencyFrames: Int
    public let stateBytes: Int
    /// Weighted VM operations for one selected channel and one source frame.
    public let weightedOperationsPerFrame: Int

    let registerCount: Int
    let stateStride: Int
    let delaySlotCount: Int
    let stateSlots: [DSPScriptStateSlot]
    let instructions: [DSPScriptInstruction]
    let stateInitializerValues: [Double]
}

public nonisolated struct DSPScriptCompilationError: Error, Sendable, LocalizedError {
    public let diagnostics: [DSPDiagnostic]

    public var errorDescription: String? {
        diagnostics.first?.message ?? "The DSP script could not be compiled."
    }
}

public nonisolated enum DSPScriptFixture: Sendable {
    case silence(durationSeconds: Double)
    case impulse(durationSeconds: Double, amplitude: Double)
    case sine(durationSeconds: Double, frequencyHz: Double, amplitude: Double)
    case sweep(
        durationSeconds: Double,
        startFrequencyHz: Double,
        endFrequencyHz: Double,
        amplitude: Double
    )
    case pinkNoise(durationSeconds: Double, amplitude: Double, seed: UInt64)
    case custom(CanonicalPCM)

    public var name: String {
        switch self {
        case .silence: return "silence"
        case .impulse: return "impulse"
        case .sine: return "sine"
        case .sweep: return "sweep"
        case .pinkNoise: return "pinkNoise"
        case .custom: return "customPCM"
        }
    }
}

public nonisolated struct DSPScriptResponsePoint: Sendable {
    public let frequencyHz: Double
    public let gainDB: Double
}

public nonisolated struct DSPScriptFixtureResult: Sendable {
    public let fixtureName: String
    public let frames: Int
    public let inputPeak: Double
    public let outputPeak: Double
    public let inputRMS: Double
    public let outputRMS: Double
    public let nonFiniteOutputSampleCount: Int
    public let scriptFaulted: Bool
    public let diagnostics: [DSPDiagnostic]
    public let responsePoints: [DSPScriptResponsePoint]
    public let estimatedWeightedOperations: UInt64
    public let estimatedProcessingMilliseconds: Double
    public let elapsedMilliseconds: Double
    public let latencyFrames: Int
    public let measuredImpulsePeakFrame: Int?
    public let expectedLatencyFrames: Int?
}
