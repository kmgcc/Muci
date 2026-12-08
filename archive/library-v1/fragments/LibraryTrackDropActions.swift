// Archived from Views/Library/LibraryTrackDragModifiers.swift (4a step 10).
// v1 drop handling over LibraryViewModel; returns as LibraryTrackActions.drop in 4b.

@MainActor
enum LibraryTrackDropActions {
    static func perform(
        _ payload: LibraryTrackDragPayload,
        target: LibraryTrackDropTarget,
        libraryVM: LibraryViewModel,
        playbackCoordinator: PlaybackCoordinator,
        uiState: UIStateViewModel
    ) async -> Bool {
        if target == .playNow {
            let tracks = libraryVM.tracks(forDragPayload: payload)
            guard playbackCoordinator.playDroppedTracks(tracks) > 0 else {
                uiState.showSidebarNotice("没有可播放的歌曲", style: .warning)
                return false
            }
            return true
        }
        guard let result = await libraryVM.applyTrackDrop(payload, to: target) else {
            uiState.showSidebarNotice("未能完成拖放操作", style: .warning)
            return false
        }
        if result.failedCount > 0 {
            uiState.showSidebarNotice("\(result.failedCount) 首歌曲未能保存", style: .warning)
            return false
        }
        if case .playlist = target {
            uiState.showSidebarNotice(result.changedCount > 0
                ? "已添加 \(result.changedCount) 首歌曲" : "歌曲已在播放列表中")
        } else {
            uiState.showSidebarNotice(result.changedCount > 0
                ? "已更新 \(result.changedCount) 首歌曲" : "歌曲归属未变")
        }
        return true
    }
}
