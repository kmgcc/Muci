//
//  TrackVersionsView.swift
//  kmgccc_player
//
//  The versions of one song, to play it from another one.
//

import MuciInterface
import MuciLibraryStore
import MuciPlayer
import PopupKit
import SwiftUI

public struct TrackVersionsView: View {
    let choice: TrackVersionChoice
    let editor: StoreTrackEditor
    let playback: PlaybackCoordinator

    @State private var versions: [TrackVersion] = []
    @Environment(\.dismiss) private var dismiss

    public init(choice: TrackVersionChoice, editor: StoreTrackEditor, playback: PlaybackCoordinator) {
        self.choice = choice
        self.editor = editor
        self.playback = playback
    }

    public var body: some View {
        AppPopupFrame(title: "播放其他版本", subtitle: versions.first?.title, systemImage: "square.stack", onClose: { dismiss() }) {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(versions, content: row)
            }
        } footer: {
            AppPopupActionGroup {
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(AppDialogGlassButtonStyle())
            }
        }
        .frame(width: 460)
        .task {
            let found = (try? await editor.sources(of: choice.trackID).versions) ?? []
            versions = found.sorted { ($0.isLossless == true ? 1 : 0, $0.bitrate ?? 0) > ($1.isLossless == true ? 1 : 0, $1.bitrate ?? 0) }
        }
    }

    private func row(_ version: TrackVersion) -> some View {
        let isPlaying = editor.isPlaying(version.id, of: choice.trackID)
        let places = [version.placeName, version.album].filter { !$0.isEmpty }.joined(separator: "，")
        let showsTitle = Set(versions.map(\.title)).count > 1
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                if showsTitle {
                    Text(version.title)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Text([version.audioSummary, places].filter { !$0.isEmpty }.joined(separator: "，"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text(version.audioSummary.isEmpty ? version.placeName : version.audioSummary)
                        .font(.callout.weight(.medium))
                    Text(places)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 12)
            if isPlaying || !version.available {
                Text(isPlaying ? "正在播放" : "暂时无法播放")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Button("播放") {
                    guard let id = UUID(uuidString: version.id) else { return }
                    playback.playVersion(id, of: choice.trackID, start: choice.start)
                    dismiss()
                }
                .buttonStyle(AppPanelButtonStyle())
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
    }
}
