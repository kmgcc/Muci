import Foundation
import MuciAudio
import MuciBackgroundWork

/// Measurement status of one track as the listener can see it.
public nonisolated enum LoudnessTrackMeasurementState: Equatable, Sendable {
    case unmeasured
    case waiting(BackgroundWorkPriority)
    case measuring(phase: LoudnessAnalysisPhase, fraction: Double?)
    case paused
    case measured
    case failed(String)
}

public nonisolated struct LoudnessLibraryProgress: Equatable, Sendable {
    public var measured: Int
    public var failed: Int
    public var remaining: Int
}
