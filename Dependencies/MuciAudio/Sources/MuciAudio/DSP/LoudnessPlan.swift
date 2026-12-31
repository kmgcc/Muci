//
//  LoudnessPlan.swift
//  kmgccc_player
//
//  What a loudness measurement reports, and the gain playback takes from it.
//

import Foundation

public nonisolated enum LoudnessAnalysisPhase: String, Codable, Equatable, Sendable {
    case readingTags
    case analyzing
    case saving

    public nonisolated var title: String {
        switch self {
        case .readingTags: "读取标签"
        case .analyzing: "分析音频"
        case .saving: "保存结果"
        }
    }
}

/// What playback applies to one track, and whether an album gain is still
/// being completed for it.
public nonisolated struct LoudnessPlaybackPlan: Equatable, Sendable {
    public var decision: LoudnessGainDecision
    /// Set when this track belongs to an album normalized as one unit.
    public var albumKey: String?
    /// The album unifies but not every measurable member is measured yet;
    /// the track gain (or unity) is used meanwhile.
    public var awaitingAlbum: Bool
    public var trackMeasured: Bool

    public init(decision: LoudnessGainDecision, albumKey: String? = nil, awaitingAlbum: Bool, trackMeasured: Bool) {
        self.decision = decision
        self.albumKey = albumKey
        self.awaitingAlbum = awaitingAlbum
        self.trackMeasured = trackMeasured
    }

    public nonisolated static let disabled = LoudnessPlaybackPlan(
        decision: .unity(source: LoudnessGainDecision.Source.disabled),
        albumKey: nil, awaitingAlbum: false, trackMeasured: false
    )
}
