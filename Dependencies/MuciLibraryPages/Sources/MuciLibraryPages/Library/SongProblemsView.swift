//
//  SongProblemsView.swift
//  kmgccc_player
//
//  Songs that did not play or arrive, each with the reason.
//

import MuciInterface
import MuciModels
import MuciPlayer
import PopupKit
import SwiftUI

public struct SongProblemsView: View {
    public let problems: SongProblems
    public let downloads: LibraryDownloads?
    /// Plays the songs again.
    public let onRetry: () -> Void

    @Environment(\.dismiss) private var dismiss

    public init(problems: SongProblems, downloads: LibraryDownloads?, onRetry: @escaping () -> Void) {
        self.problems = problems
        self.downloads = downloads
        self.onRetry = onRetry
    }

    public var body: some View {
        AppPopupFrame(
            title: problems.kind == .playback ? "无法播放的歌曲" : "未能下载的歌曲", systemImage: "exclamationmark.circle",
            onClose: { dismiss() }, showsFooter: false
        ) {
            AppPopupScrollRegion {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(problems.songs) { row($0) }
                }
            } actions: {
                AppPopupActionGroup {
                    if problems.kind == .download, let downloads {
                        Button("重新下载") {
                            let ids = problems.songs.map(\.id.uuidString)
                            downloads.download(.tracks(ids), .init(download: ids))
                            dismiss()
                        }
                        .buttonStyle(AppDialogGlassButtonStyle())
                    }
                    if problems.kind == .playback {
                        Button("重试") {
                            onRetry()
                            dismiss()
                        }
                        .buttonStyle(AppDialogGlassButtonStyle())
                    }
                    Button("完成") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(AppDialogGlassButtonStyle(kind: .primary))
                }
            }
        } footer: {
            EmptyView()
        }
        .frame(width: 480, height: 400)
    }

    private func row(_ song: SkippedSongs.Song) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(song.title.isEmpty ? "未知歌曲" : song.title)
                .font(.callout.weight(.medium))
                .lineLimit(1)
            if !song.artist.isEmpty {
                Text(song.artist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text(song.reason)
                .font(.caption)
                .foregroundStyle(.orange)
                .lineLimit(2)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}
