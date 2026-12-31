import MuciInterface
import MuciLibraryPages
import MuciLibraryStore
import MuciModels
import MuciPlayer
import MuciTheme
import PopupKit
import SwiftUI

/// Songs that look like the same recording, group by group. Groups stay
/// as they were when the sheet opened, so a group with one song left
/// remains in view until the sheet closes.
struct LibraryDuplicateReviewView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.libraryTrackActions) private var actions
    @Environment(PlaybackCoordinator.self) private var playbackCoordinator
    @Environment(AppSettings.self) private var appSettings
    @EnvironmentObject private var themeStore: ThemeStore

    let delete: ([UUID]) async -> Void

    @State private var groups: [DuplicateGroup]
    @State private var deletionRequest: TrackDeletionConfirmationRequest?
    @State private var deletingIDs: Set<UUID> = []

    init(groups: [DuplicateGroup], delete: @escaping ([UUID]) async -> Void) {
        _groups = State(initialValue: groups)
        self.delete = delete
    }

    var body: some View {
        AppPopupFrame(title: "重复歌曲审查", systemImage: "square.on.square", onClose: { dismiss() }) {
            if groups.isEmpty {
                ContentUnavailableView("没有重复候选", systemImage: "checkmark.circle")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                AppPopupScrollRegion {
                    LazyVStack(spacing: AppPopupStyle().rowSpacing) {
                        ForEach(groups) { group in groupRow(group) }
                    }
                }
            }
        } footer: {
            Button("完成") { dismiss() }
                .buttonStyle(AppDialogGlassButtonStyle())
                .keyboardShortcut(.cancelAction)
        }
        .frame(width: 680, height: 660)
        .trackDeletionConfirmation(item: $deletionRequest) { ids in deleteSongs(ids) }
    }

    private func groupRow(_ group: DuplicateGroup) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(group.title)
                    .font(.headline)
                    .lineLimit(1)
                if !group.artist.isEmpty {
                    Text(group.artist)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            ForEach(group.songs) { song in
                if let id = UUID(uuidString: song.id) { songRow(song, id: id, canDelete: group.songs.count > 1) }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func songRow(_ song: DuplicateGroup.Song, id: UUID, canDelete: Bool) -> some View {
        QueueTrackArtworkContent(trackID: id, side: 22, tintMode: appSettings.artworkTintMode) { _, tint in
            HStack(spacing: 10) {
                Image(systemName: song.available ? "music.note" : "exclamationmark.triangle")
                    .foregroundStyle(song.available ? (tint ?? themeStore.accentColor) : Color.orange)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 3) {
                    Text(song.title.isEmpty ? "未命名歌曲" : song.title)
                        .font(.body.weight(.medium))
                        .foregroundStyle(tint ?? .primary)
                        .lineLimit(1)
                    Text(song.path)
                        .font(.caption)
                        .foregroundStyle(tint?.opacity(0.78) ?? .secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button { play(id) } label: {
                    Image(systemName: "play.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 34, height: 34)
                        .foregroundStyle(tint ?? themeStore.accentColor)
                        .background((tint ?? themeStore.accentColor).opacity(0.12), in: Circle())
                }
                .buttonStyle(.plain)
                .help("播放")
                .accessibilityLabel("播放")
                .disabled(!song.available)

                if canDelete {
                    Button {
                        deletionRequest = TrackDeletionConfirmationRequest(trackIDs: [id], title: song.title)
                    } label: {
                        Image(systemName: "trash.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 34, height: 34)
                            .foregroundStyle(.red)
                            .background(Color.red.opacity(0.11), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("从资料库删除")
                    .accessibilityLabel("从资料库删除")
                    .disabled(deletingIDs.contains(id))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 68)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private func play(_ id: UUID) {
        Task {
            guard let track = await actions.tracks([id]).first else { return }
            playbackCoordinator.playTrack(track, inQueueFrom: [track])
        }
    }

    private func deleteSongs(_ ids: [UUID]) {
        deletingIDs.formUnion(ids)
        Task {
            await delete(ids)
            deletingIDs.subtract(ids)
            let left = await Set(actions.tracks(ids).map(\.id.uuidString))
            let gone = Set(ids.map(\.uuidString)).subtracting(left)
            for index in groups.indices { groups[index].songs.removeAll { gone.contains($0.id) } }
        }
    }
}
