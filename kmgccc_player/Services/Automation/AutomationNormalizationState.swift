//
//  AutomationNormalizationState.swift
//  kmgccc_player
//
//  What normalization does to the song that plays, for clients.
//

import Foundation
import MuciAudio
import MuciPlayer
import PlayerAutomationProtocol

extension StorePlaybackStack {
    /// What normalization does to the song that plays, for clients.
    var audioNormalizationState: [String: AutomationJSONValue] {
        let plan = playbackService.currentLoudnessPlan
        var state: [String: AutomationJSONValue] = [
            "gainDB": .number(playbackService.currentLoudnessGainDB),
            "source": .string(playbackService.currentLoudnessSource),
            "peakBasis": .string(playbackService.currentLoudnessPeakBasis),
            "awaitingAlbum": .boolean(plan?.awaitingAlbum ?? false),
            "albumKey": plan?.albumKey.map(AutomationJSONValue.string) ?? .null,
            "audibleGainDB": playbackService.audibleLoudnessGainDB.map(AutomationJSONValue.number) ?? .null,
            "diagnostics": AutomationResponseSupport.jsonValue(for: playbackService.currentLoudnessDiagnostics) ?? .array([]),
        ]
        if let measured = plan?.decision.measuredLUFS { state["measuredLUFS"] = .number(measured) }
        return state
    }
}
