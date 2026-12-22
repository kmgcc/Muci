import SwiftUI

/// The now-playing operations every skin host offers in the same order: enrichment
/// details, the shared track actions, then the external-playback override editor.
/// Built-in mini players and scene fallback menus both render this, so a new item
/// reaches both surfaces instead of drifting between them.
struct NowPlayingMenuCapabilities: Equatable {
    let showsMusicEnrichment: Bool
    let showsExternalOverride: Bool

    init(source: PlaybackSource, externalStableKey: String?, hasMusicEnrichment: Bool) {
        showsMusicEnrichment = hasMusicEnrichment
        showsExternalOverride = source.isExternal && externalStableKey != nil
    }
}

struct SkinSceneNowPlayingMenuItems: View {
    @Environment(\.skinSceneActions) private var actions
    @Environment(PlaybackCoordinator.self) private var playback

    var body: some View {
        let presentation = playback.stablePresentation
        let capabilities = NowPlayingMenuCapabilities(
            source: presentation.source,
            externalStableKey: presentation.externalStableKey,
            hasMusicEnrichment: presentation.musicEnrichment != nil
        )
        let hasTrackActions = presentation.localTrack != nil
        if capabilities.showsMusicEnrichment {
            Button {
                actions.openMusicInfo()
            } label: {
                Label("音乐资料", systemImage: "text.book.closed")
            }
            if hasTrackActions || capabilities.showsExternalOverride {
                Divider()
            }
        }
        if hasTrackActions {
            SkinSceneTrackMenuItems()
            if capabilities.showsExternalOverride {
                Divider()
            }
        }
        if capabilities.showsExternalOverride {
            Button {
                actions.openExternalInfo()
            } label: {
                Label("编辑外部播放覆盖信息", systemImage: "slider.horizontal.3")
            }
        }
    }
}
