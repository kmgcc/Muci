//
//  TrackLoudnessMetadataSection.swift
//  myPlayer2
//
//  Loudness measurement shown on the "more information" tab of the song and
//  batch information editors, with a button to measure again.
//

import MuciAudio
import MuciBackgroundWork
import MuciInterface
import MuciPlayer
import MuciTheme
import SwiftUI

struct TrackLoudnessMetadataSection: View {
    let trackIDs: [UUID]

    @Environment(\.storeLibrarySession) private var session
    @EnvironmentObject private var themeStore: ThemeStore
    @State private var records: [UUID: LoudnessTrackRecord] = [:]

    var body: some View {
        if let service = session?.work?.loudness, !trackIDs.isEmpty {
            SettingsSection("响度", headerTrailing: {
                Button {
                    service.startMeasuring(trackIDs, force: true)
                } label: {
                    Label("重新测量", systemImage: "waveform")
                }
                .buttonStyle(AppPanelButtonStyle())
                .font(.system(size: SettingsStyleTokens.descriptionFontSize, weight: .medium))
                .disabled(isMeasuring(service))
            }) {
                VStack(alignment: .leading, spacing: 8) {
                    if trackIDs.count == 1, let id = trackIDs.first {
                        singleRows(service: service, trackID: id)
                    } else {
                        batchRows(service: service)
                    }
                }
            }
            .task(id: reloadKey(service)) {
                records = await service.records(trackIDs)
            }
        }
    }

    // MARK: Rows

    @ViewBuilder
    private func singleRows(service: StoreLoudnessService, trackID: UUID) -> some View {
        let measurement = records[trackID]?.measurement
        row("状态", stateText(service.state(of: trackID)))
        row("综合响度", measurement?.integratedLUFS.map { "\(Self.number($0)) LUFS" } ?? "")
        row("真峰值", measurement?.truePeakDBTP.map { "\(Self.number($0)) dBTP" } ?? "")
        row("采样峰值", measurement?.samplePeakDBFS.map { "\(Self.number($0)) dBFS" } ?? "")
        row("测量时间", records[trackID].map { $0.analyzedAt.formatted(date: .abbreviated, time: .shortened) } ?? "")
    }

    @ViewBuilder
    private func batchRows(service: StoreLoudnessService) -> some View {
        let states = trackIDs.map { service.state(of: $0) }
        let measured = states.count { $0 == .measured }
        let failed = states.count { if case .failed = $0 { true } else { false } }
        let values = trackIDs.compactMap { records[$0]?.measurement?.integratedLUFS }
        row("已测量", "\(measured.formatted()) / \(trackIDs.count.formatted()) 首")
        if failed > 0 {
            row("无法测量", "\(failed.formatted()) 首")
        }
        if let low = values.min(), let high = values.max() {
            row("综合响度", low == high
                ? "\(Self.number(low)) LUFS"
                : "\(Self.number(low)) 至 \(Self.number(high)) LUFS")
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        TrackInfoValueRow(LocalizedStringKey(label), value: value)
    }

    // MARK: State

    private func stateText(_ state: LoudnessTrackMeasurementState) -> String {
        switch state {
        case .unmeasured: "未测量"
        case .waiting: "等待测量"
        case .measuring(let phase, let fraction):
            fraction.map { "\(phase.title) \(Int(($0 * 100).rounded()))%" } ?? phase.title
        case .paused: "已暂停"
        case .measured: "已测量"
        case .failed(let message): message
        }
    }

    private func isMeasuring(_ service: StoreLoudnessService) -> Bool {
        trackIDs.contains { id in
            switch service.state(of: id) {
            case .waiting(let priority): priority == .userRequested
            case .measuring: true
            default: false
            }
        }
    }

    /// Changes whenever one of the songs gets a new result, so the records
    /// shown are reloaded.
    private func reloadKey(_ service: StoreLoudnessService) -> [Int] {
        trackIDs.map { service.revision(of: $0) }
    }

    private static func number(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(1)))
    }
}
