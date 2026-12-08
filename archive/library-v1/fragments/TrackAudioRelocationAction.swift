// Archived from Views/MiniPlayer/NowPlayingInfoContextMenu.swift (4a step 10).
// v1 relocation over LibraryViewModel; the store's relocate command replaces it in 4c.

@MainActor
private struct TrackAudioRelocationAction {
    let libraryVM: LibraryViewModel
    let uiState: UIStateViewModel

    func run(for track: Track) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = AudioFormatSupport.playableOpenPanelContentTypes
        panel.prompt = "选择"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let access = LibraryInitialImportSelection(urls: [url])
        Task {
            defer { access.release() }
            do {
                let proposal = try await libraryVM.prepareTrackRelocation(
                    trackID: track.id,
                    selectedURL: url
                )
                let confirmed = !proposal.requiresReplacementConfirmation
                    || confirmReplacement(fileName: url.lastPathComponent)
                guard confirmed else { return }
                try await libraryVM.relocateTrack(
                    proposal,
                    confirmedReplacement: confirmed
                )
                uiState.showSidebarNotice("音频文件已连接")
            } catch SourceReconnectServiceError.unsupportedAudioFormat {
                uiState.showSidebarNotice("不支持所选音频格式", style: .warning)
            } catch {
                uiState.showSidebarNotice("音频文件没有连接", style: .warning)
            }
        }
    }

    private func confirmReplacement(fileName: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "替换音频文件？"
        alert.informativeText = "“\(fileName)”与原文件身份不同。继续后会保留歌曲信息，只更新音频位置。"
        alert.addButton(withTitle: "替换")
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }
}
