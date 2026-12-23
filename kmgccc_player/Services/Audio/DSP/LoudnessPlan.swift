//
//  LoudnessPlan.swift
//  kmgccc_player
//
//  What a loudness measurement reports, and the gain playback takes from it.
//

import Foundation
import PlayerAutomationProtocol

nonisolated enum LoudnessAnalysisPhase: String, Codable, Equatable, Sendable {
    case readingTags
    case analyzing
    case saving

    nonisolated var title: String {
        switch self {
        case .readingTags: "读取标签"
        case .analyzing: "分析音频"
        case .saving: "保存结果"
        }
    }
}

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

/// What playback applies to one track, and whether an album gain is still
/// being completed for it.
nonisolated struct LoudnessPlaybackPlan: Equatable, Sendable {
    var decision: LoudnessGainDecision
    /// Set when this track belongs to an album normalized as one unit.
    var albumKey: String?
    /// The album unifies but not every measurable member is measured yet;
    /// the track gain (or unity) is used meanwhile.
    var awaitingAlbum: Bool
    var trackMeasured: Bool

    nonisolated static let disabled = LoudnessPlaybackPlan(
        decision: .unity(source: LoudnessGainDecision.Source.disabled),
        albumKey: nil, awaitingAlbum: false, trackMeasured: false
    )
}
