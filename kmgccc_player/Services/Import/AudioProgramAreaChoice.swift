//
//  AudioProgramAreaChoice.swift
//  kmgccc_player
//
//  An audio area of a disc waiting to be chosen.
//

import Foundation
import Observation

@MainActor
@Observable
final class AudioProgramAreaChoice: Identifiable {
    let id: UUID
    let title: String
    let labels: [String]
    let trackTitles: [String]
    let actionTitle: String
    let systemImage: String
    let fileName: String
    let areas: [Int]
    var selectedArea: Int
    private var completion: ((Int?) -> Void)?

    init(id: UUID = UUID(), title: String = "选择 SACD 音频区域", labels: [String] = [], trackTitles: [String] = [], actionTitle: String = "导入", systemImage: String = "opticaldisc", fileName: String, areas: [Int], selectedArea: Int, completion: @escaping (Int?) -> Void) {
        self.id = id
        self.title = title
        self.labels = labels
        self.trackTitles = trackTitles
        self.actionTitle = actionTitle
        self.systemImage = systemImage
        self.fileName = fileName
        self.areas = areas
        self.selectedArea = selectedArea
        self.completion = completion
    }
    func finish(_ area: Int?) {
        let callback = completion
        completion = nil
        callback?(area)
    }
}
