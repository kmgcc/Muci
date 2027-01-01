//
//  TrackSourcesSection.swift
//  kmgccc_player
//
//  Where a song comes from: its own source, the others of the same
//  recording, and songs that may belong to it.
//

import MuciFoundation
import MuciInterface
import MuciLibraryStore
import MuciPlayer
import SwiftUI

public struct TrackSourcesSection: View {
    let editor: StoreTrackEditor
    let trackID: UUID

    @State private var sources: TrackSources?
    @State private var isChanging = false
    @State private var failure: String?

    public init(editor: StoreTrackEditor, trackID: UUID) {
        self.editor = editor
        self.trackID = trackID
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let sources, !sources.versions.isEmpty {
                SettingsSection("音乐来源") {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(sources.versions) { version in
                            row(version, status: status(version)) {
                                if version.id != trackID.uuidString {
                                    button("拆开") { try await editor.separate(version.id) }
                                }
                            }
                        }
                        if !sources.candidates.isEmpty {
                            Text("可能是同一首歌")
                                .settingsRowLabelStyle()
                                .padding(.top, 4)
                            ForEach(sources.candidates) { version in
                                row(version, status: version.album) {
                                    button("合并") { try await editor.merge([trackID.uuidString, version.id]) }
                                }
                            }
                        }
                        if let failure { Text(failure).settingsDescriptionStyle() }
                    }
                }
            }
        }
        // A container, not an empty Group: the task only starts once the page exists.
        .task(id: trackID) { await load() }
    }

    private func row(_ version: TrackVersion, status: String?, @ViewBuilder action: () -> some View) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(version.placeName).settingsRowLabelStyle()
                let detail = [version.audioSummary, status ?? ""].filter { !$0.isEmpty }.joined(separator: "，")
                if !detail.isEmpty { Text(detail).settingsDescriptionStyle() }
            }
            Spacer(minLength: 12)
            action()
        }
    }

    private func button(_ title: LocalizedStringKey, _ change: @escaping () async throws -> Void) -> some View {
        Button(title) {
            isChanging = true
            Task {
                do {
                    failure = nil
                    try await change()
                } catch { failure = error.localizedDescription }
                await load()
                isChanging = false
            }
        }
        .buttonStyle(AppPanelButtonStyle())
        .disabled(isChanging)
    }

    private func status(_ version: TrackVersion) -> String? {
        if editor.isPlaying(version.id, of: trackID) { return "正在播放" }
        return version.available ? nil : "暂时无法播放"
    }

    private func load() async {
        do {
            sources = try await editor.sources(of: trackID)
        } catch {
            Log.warning("[TrackSourcesSection] load failed: \(error)", category: .library)
        }
    }
}

extension TrackVersion {
    var placeName: String {
        switch place {
        case .library: "资料库"
        case .folder(let name): name ?? "本地文件"
        case .server(_, let name): name
        }
    }

    /// For example "FLAC，44.1 kHz，16 bit，900 kbps".
    var audioSummary: String {
        var parts: [String] = []
        if let format, !format.isEmpty { parts.append(format.uppercased()) }
        if let sampleRate, sampleRate > 0 { parts.append((sampleRate / 1000).formatted(.number.precision(.fractionLength(0...1))) + " kHz") }
        if isLossless == true, let bitDepth, bitDepth > 0 { parts.append("\(bitDepth) bit") }
        if let bitrate, bitrate > 0 { parts.append("\(bitrate) kbps") }
        return parts.joined(separator: "，")
    }
}
