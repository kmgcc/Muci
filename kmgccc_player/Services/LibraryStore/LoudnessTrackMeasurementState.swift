import Foundation
import MuciAudio
import MuciBackgroundWork

/// Measurement status of one track as the listener can see it.
nonisolated enum LoudnessTrackMeasurementState: Equatable, Sendable {
    case unmeasured
    case waiting(BackgroundWorkPriority)
    case measuring(phase: LoudnessAnalysisPhase, fraction: Double?)
    case paused
    case measured
    case failed(String)
}

nonisolated struct LoudnessLibraryProgress: Equatable, Sendable {
    var measured: Int
    var failed: Int
    var remaining: Int
}
