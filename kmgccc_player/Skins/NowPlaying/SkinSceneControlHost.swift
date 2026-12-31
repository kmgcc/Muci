import AppKit
import MotionKit
import MuciAudio
import MuciFoundation
import MuciInterface
import MuciLibraryPages
import MuciModels
import MuciPlayer
import MuciSkins
import MuciTheme
import SwiftUI

/// Ephemeral UI belongs to the host, not to each component. Commands still use the
/// existing coordinator; sheets, mandatory chrome and Quick Panel stay above the scene.
struct SkinSceneControlHost<Content: View>: View {
    let surface: SkinSurface
    let lyricsVisible: Bool
    let onExit: () -> Void
    let onRestore: () -> Void
    let onReload: () -> Void
    let onToggleLyrics: () -> Void
    /// The skin's own foreground policy, as the built-in fullscreen host applies it.
    var controlForeground: SkinPresentationPolicy.ControlForeground = .chrome
    /// Where the skin asks the Quick Panel to open.
    var panelPlacement: SkinPresentationPolicy.PanelPlacement = .center
    var trackDetailPresentation: SkinPresentationPolicy.TrackDetailPresentation = .host
    var scrollVolume = false
    @ViewBuilder let content: () -> Content

    @Environment(PlaybackCoordinator.self) private var playback
    @Environment(\.libraryTrackActions) private var trackActions
    @Environment(LibraryCacheServices.self) private var caches
    @Environment(AppSettings.self) private var settings
    @Environment(UIStateViewModel.self) private var uiState
    @Environment(PlayerViewModel.self) private var player
    @EnvironmentObject private var theme: ThemeStore
    @EnvironmentObject private var appSession: AppSessionHost
    @Environment(\.motionArtworkFullscreenCoordinator) private var motionFullscreen
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.motionTokens) private var motionTokens
    @Environment(\.skinResolvedFullscreenGlass) private var resolvedGlass
    @State private var controls = FullscreenBottomControlsCoordinator()
    @State private var providedControls: Set<SkinSceneControl> = []
    @State private var hitRegions = SkinSceneHitRegions()
    @State private var editingTrack: Track?
    @State private var editingExternalInfo = false
    @State private var showingSettings = false
    @State private var detailTrack: Track?
    @State private var detailDismissID: UUID?
    @State private var deletionRequest: TrackDeletionConfirmationRequest?
    @State private var showingMusicInfo = false
    @State private var volumeHUDVisible = false
    @State private var volumeHUDValue = AppSettings.defaultVolume
    @State private var volumeHUDHideTask: Task<Void, Never>?

    private var nativeContext: SkinNativeControlsContext {
        let material = resolvedGlass.controls
        let profile = FullscreenMiniPlayerForegroundStrategy.resolve(
            palette: theme.semanticPalette, localArtworkPolarity: nil,
            hasArtworkThemeColor: theme.palette != nil, controlForeground: controlForeground,
            colorScheme: theme.colorScheme, materialStyle: material, fullscreenArtBackgroundEnabled: settings.fullscreenArtBackgroundEnabled
        )
        return .init(
            presentation: .init(
                glassStyle: .init(colorScheme: profile.complementaryGlassColorScheme, accentColor: theme.accentColor, materialStyle: material),
                overlayGlassStyle: .init(
                    colorScheme: profile.complementaryGlassColorScheme,
                    accentColor: theme.accentColor,
                    materialStyle: resolvedGlass.overlays
                ),
                miniPlayerForegroundProfile: profile,
                playbackMode: playback.stablePresentation.localPlaybackOrderMode ?? settings.playbackOrderMode,
                hasTrack: playback.stablePresentation.hasTrack, isShowingLyrics: lyricsVisible,
                isVolumeControlEnabled: playback.stablePresentation.isVolumeControlEnabled,
                usesAdaptiveVolumeForeground: false, showsPlaybackModeRetapTip: false,
                isMotionArtworkFullscreenActive: motionFullscreen?.isActive == true
            ),
            actions: .init(
                exitFullscreen: surface == .fullscreen ? onExit : enterFullscreen,
                toggleLyrics: onToggleLyrics,
                exitMotionArtworkFullscreen: { [weak coordinator = motionFullscreen] in
                    coordinator?.exit(motionPolicy: motionPolicy, motionTokens: motionTokens)
                },
                setQuickAppearancePanelPresented: { presented in
                    if surface == .fullscreen { controls.isQuickAppearancePanelPresented = presented }
                    else { presentSettings() }
                },
                hotZoneHoverChanged: { _ in }, centerHoverChanged: { _ in },
                leadingHoverChanged: { _ in }, trailingHoverChanged: { _ in },
                appearancePanelHoverChanged: { _ in }, progressDraggingChanged: { _ in },
                volumeAdjustingChanged: { _ in }, interaction: {},
                playbackModeChanged: { playback.setPlaybackOrderMode($0) },
                currentPlaybackModeRetapped: { _ in uiState.toggleWindowPlaybackQueue() },
                editTrackRequested: { editingTrack = $0 }, editExternalInfoRequested: { editingExternalInfo = true },
                showDetailRequested: { detailTrack = $0 }, dismissPlaybackModeRetapTip: {}
            ), controls: controls
        )
    }

    var body: some View {
        let native = nativeContext
        let sceneDetail = trackDetailPresentation == .scene ? detailTrack : nil
        let topTrailingControlsWidth = SkinSceneTopTrailingControls.width(surface: surface, providedControls: providedControls)
        content()
            .environment(\.skinNativeControls, native)
            .environment(\.skinSceneHitRegions, hitRegions)
            .environment(\.skinSceneActions, actions)
            .environment(\.skinSceneHostOverlays, SkinSceneHostOverlays(
                quickPanelVisible: controls.isQuickAppearancePanelPresented, track: sceneDetail,
                detail: sceneDetail.map(trackActions.detail)
            ))
            .environment(\.skinSceneTopTrailingControlsWidth, topTrailingControlsWidth)
            .onPreferenceChange(SkinSceneControlsKey.self) { providedControls = $0 }
            .overlay {
                if scrollVolume { volumeLayer(native) }
            }
            .overlay(alignment: .topTrailing) {
                if surface == .fullscreen {
                    HStack(spacing: SkinSceneTopTrailingControls.spacing) {
                        if !providedControls.contains(.fullscreen) { SkinActionButton(reportsControls: false, kind: .fullscreen, configuration: .init()) }
                        if !providedControls.contains(.lyricsToggle) { SkinActionButton(reportsControls: false, kind: .lyricsToggle, configuration: .init()) }
                        if !providedControls.contains(.quickPanel) { SkinActionButton(reportsControls: false, kind: .quickPanel, configuration: .init()) }
                    }
                    .environment(\.skinNativeControls, native)
                    .environment(\.skinSceneSurface, surface)
                    .environment(\.skinSceneActions, actions)
                    .padding(SkinSceneTopTrailingControls.padding)
                }
            }
            .overlay {
                GeometryReader { proxy in
                    if controls.isQuickAppearancePanelPresented {
                        let margin: CGFloat = 32
                        let scale = max(0.1, min(1, (proxy.size.width - 2 * margin) / 560, (proxy.size.height - 2 * margin) / 690))
                        let size = FullscreenQuickAppearancePanel.panelSize(for: scale)
                        Color.clear.contentShape(Rectangle())
                            .onTapGesture { controls.isQuickAppearancePanelPresented = false }
                            .skinControlRegion()
                        RegionalForeground(fallback: native.presentation.quickPanelForegroundProfile) { profile in
                            FullscreenQuickAppearancePanel(
                                scale: scale, glassStyle: native.presentation.resolvedOverlayGlassStyle.withScheme(profile.colorScheme),
                                foregroundProfile: profile,
                                onDismiss: { controls.isQuickAppearancePanelPresented = false }
                            )
                        }
                        .frame(width: size.width, height: size.height)
                        .skinControlRegion()
                        .position(x: panelCenterX(width: proxy.size.width, panelWidth: size.width, margin: margin), y: proxy.size.height / 2)
                        // Offset rather than scale keeps the AppKit-backed controls at a stable size.
                        .transition(.opacity.combined(with: .offset(panelEntryOffset)))
                    }
                }
                .motionAnimation(.control, value: controls.isQuickAppearancePanelPresented)
            }
            .overlay {
                // The track detail as the built-in fullscreen shows it: a glass card inside the window.
                GeometryReader { proxy in
                    if trackDetailPresentation == .host, let track = detailTrack {
                        let detail = trackActions.detail(track)
                        let scale = max(0.1, min(1, (proxy.size.width - 64) / 580, (proxy.size.height - 64) / 640))
                        Color.black.opacity(0.001)
                            .contentShape(Rectangle())
                            .onTapGesture { detailTrack = nil }
                            .skinControlRegion()
                            .transition(.opacity)
                        RegionalForeground(fallback: native.presentation.quickPanelForegroundProfile) { profile in
                            FullscreenDetailReaderPanel(
                                title: detail.subtitle, attributionNote: detail.attributionNote, text: detail.text,
                                scale: scale, foregroundProfile: profile, onDismiss: { detailTrack = nil }
                            )
                        }
                        .skinControlRegion()
                        .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
                        .transition(.opacity.combined(with: .offset(x: 0, y: 8)))
                    }
                }
                .motionAnimation(.navigation, value: detailTrack?.id)
            }
            .overlayPreferenceValue(SkinControlRegionKey.self) { anchors in
                GeometryReader { proxy in
                    SkinSceneHitRegionBridge(regions: hitRegions, rectangles: anchors.map { proxy[$0] })
                        .allowsHitTesting(false)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: DebugUIHooks.fullscreenQuickPanelToggleNotification)) { _ in
                guard surface == .fullscreen else { return }
                controls.isQuickAppearancePanelPresented.toggle()
            }
            .sheet(item: $editingTrack) { track in
                if let editor = trackActions.editor { editor(track.id).environmentObject(theme) }
            }
            .sheet(isPresented: $showingMusicInfo) {
                let presentation = playback.stablePresentation
                if let snapshot = presentation.musicEnrichment {
                    MusicEnrichmentDetailView(snapshot: snapshot, title: presentation.title, artist: presentation.artist)
                        .environmentObject(theme)
                }
            }
            .trackDeletionConfirmation(item: $deletionRequest) { ids in
                Task { await trackActions.delete?(ids) }
            }
            .sheet(isPresented: $editingExternalInfo) {
                ExternalPlaybackInfoEditorView(
                    presentation: playback.presentation, metadataStore: caches.externalPlaybackMetadataStore,
                    onSaved: { playback.invalidateExternalPlaybackResolution(onlyOffsetChanged: $0) }
                ).environmentObject(theme)
            }
            .sheet(isPresented: $showingSettings, onDismiss: {
                AppPromptCoordinator.shared.setObstruction(.settingsSheet, active: false)
            }) {
                SettingsView(hasActiveLibrarySession: true)
                    .environmentObject(appSession)
                    .environmentObject(theme)
            }
            .onExitCommand(perform: detailTrack == nil ? nil : { detailTrack = nil })
            // In fullscreen, Esc reaches the fullscreen manager first; it asks transient
            // overlays to close before it leaves fullscreen.
            .onChange(of: detailTrack?.id, initial: true) { _, id in
                if id != nil, detailDismissID == nil {
                    detailDismissID = FullscreenTransientDismissCoordinator.shared.register {
                        guard detailTrack != nil else { return false }
                        detailTrack = nil
                        return true
                    }
                } else if id == nil, let registered = detailDismissID {
                    FullscreenTransientDismissCoordinator.shared.unregister(registered)
                    detailDismissID = nil
                }
            }
            .onDisappear {
                if let registered = detailDismissID { FullscreenTransientDismissCoordinator.shared.unregister(registered) }
                detailDismissID = nil
            }
    }

    /// The scroll wheel sets the volume anywhere over the scene, yielding to whatever else
    /// under the pointer scrolls and to open panels.
    private func volumeLayer(_ native: SkinNativeControlsContext) -> some View {
        GeometryReader { proxy in
            let scale = max(0.8, min(1.2, min(proxy.size.width, proxy.size.height) / 900))
            let profile = native.presentation.miniPlayerForegroundProfile
            ZStack {
                PanoramicArtworkVolumeScrollArea(
                    volume: Binding(get: { playback.presentation.volume }, set: { playback.setVolume($0) }),
                    isEnabled: playback.stablePresentation.isVolumeControlEnabled,
                    onAdjustment: adjustVolume,
                    coversWholeArea: true,
                    yields: { event in
                        controls.isQuickAppearancePanelPresented || detailTrack != nil
                            || SkinSceneScrollRegion.RegionView.claims(event) || SkinScrollYieldRegion.YieldView.claims(event)
                            || Self.scrollsUnderPointer(event)
                    }
                )
                if volumeHUDVisible {
                    RegionalForeground(fallback: profile) { ink in
                        VolumeScrollHUD(
                            volume: volumeHUDValue, scale: scale, foregroundProfile: ink,
                            glassStyle: native.presentation.resolvedOverlayGlassStyle.withScheme(ink.complementaryGlassColorScheme)
                        )
                    }
                    .transition(motionPolicy != .full ? .opacity : .opacity.combined(with: .scale(scale: 0.92)))
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .allowsHitTesting(false)
        .motionAnimation(.microInteraction, value: volumeHUDVisible)
    }

    private func adjustVolume(_ adjustment: Double) {
        let current = playback.presentation.volume
        let next = VolumeControlBehavior.clamped(current + adjustment)
        guard abs(next - current) > 0.0001 else { return }
        volumeHUDValue = next
        playback.setVolume(next)
        volumeHUDHideTask?.cancel()
        volumeHUDVisible = true
        volumeHUDHideTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled else { return }
            volumeHUDVisible = false
            volumeHUDHideTask = nil
        }
    }

    /// A list, text or other scroll view under the pointer keeps its own scrolling.
    private static func scrollsUnderPointer(_ event: NSEvent) -> Bool {
        guard let content = event.window?.contentView else { return false }
        let point = content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
        var view = content.hitTest(point)
        while let current = view {
            if current is NSScrollView { return true }
            view = current.superview
        }
        return false
    }

    private func panelCenterX(width: CGFloat, panelWidth: CGFloat, margin: CGFloat) -> CGFloat {
        switch panelPlacement {
        case .center: width / 2
        case .leading: margin + panelWidth / 2
        case .trailing: width - margin - panelWidth / 2
        }
    }

    /// The panel slides in from the edge it sits against; a centred panel rises slightly.
    private var panelEntryOffset: CGSize {
        switch panelPlacement {
        case .center: CGSize(width: 0, height: 12)
        case .leading: CGSize(width: -24, height: 0)
        case .trailing: CGSize(width: 24, height: 0)
        }
    }

    private func presentSettings() {
        AppPromptCoordinator.shared.setObstruction(.settingsSheet, active: true)
        showingSettings = true
    }

    private func enterFullscreen() { FullscreenWindowManager.shared.showFullscreenPlayerInWindow() }

    private var actions: SkinSceneActions {
        .init(
            playPause: { playback.playPause() }, previous: { playback.previous() }, next: { playback.next() },
            seek: { playback.seek(to: $0) }, setVolume: { playback.setVolume($0) },
            setPlaybackOrder: { playback.setPlaybackOrderMode($0) },
            setExternalPlaybackOrder: { playback.setAppleMusicPlaybackMode($0) },
            like: {
                guard let track = playback.stablePresentation.localTrack else { return }
                guard let setLikeState = trackActions.setLikeState else { return }
                let liked = trackActions.likeState(track.id) == .liked
                Task { await setLikeState(liked ? .none : .liked, track.id) }
            },
            toggleQueue: { uiState.toggleWindowPlaybackQueue() }, toggleLyrics: onToggleLyrics,
            enterFullscreen: enterFullscreen, exit: onExit,
            openSettings: { presentSettings() }, openQuickPanel: { if surface == .fullscreen { controls.isQuickAppearancePanelPresented = true } else { presentSettings() } },
            reload: onReload, restore: onRestore,
            stop: { playback.stop() },
            playQueueIndex: { index in
                guard player.currentQueueTracks.indices.contains(index) else { return }
                playback.playTrackFromQueue(at: index, expectedTrackID: player.currentQueueTracks[index].id)
            },
            openTrackDetail: { detailTrack = playback.stablePresentation.localTrack },
            closeTrackDetail: { detailTrack = nil },
            openTrackEdit: { if trackActions.editor != nil { editingTrack = playback.stablePresentation.localTrack } },
            openExternalInfo: { if playback.stablePresentation.source != .local { editingExternalInfo = true } },
            play: { playback.resume() }, pause: { playback.pause() }, seekAndResume: { playback.seekAndResumeIfNeeded(to: $0) },
            setLikeState: { state in
                guard let track = playback.stablePresentation.localTrack else { return }
                Task { await trackActions.setLikeState?(state, track.id) }
            },
            toggleDislike: {
                guard let track = playback.stablePresentation.localTrack else { return }
                guard let setLikeState = trackActions.setLikeState else { return }
                let disliked = trackActions.likeState(track.id) == .disliked
                Task { await setLikeState(disliked ? .none : .disliked, track.id) }
            },
            addToPlaylist: { id in
                guard let track = playback.stablePresentation.localTrack else { return }
                Task {
                    if let id {
                        guard let target = trackActions.playlists().first(where: { $0.id == id.uuidString }) else { return }
                        await trackActions.addToPlaylist?([track.id], target)
                    } else {
                        await trackActions.addToNewPlaylist?([track.id])
                    }
                }
            },
            deleteTrack: {
                guard trackActions.delete != nil, let track = playback.stablePresentation.localTrack else { return }
                deletionRequest = TrackDeletionConfirmationRequest(tracks: [track])
            },
            openMusicInfo: { if playback.stablePresentation.musicEnrichment != nil { showingMusicInfo = true } },
            showArtist: { navigate { trackActions.showArtist?($0.id) } },
            showAlbum: { navigate { trackActions.showAlbum?($0.id) } },
            selectOutput: { uid in
                guard settings.audioOutputDeviceUID != uid else { return }
                settings.audioOutputDeviceUID = uid
                NotificationCenter.default.post(name: .audioOutputDevicePreferenceDidChange, object: nil)
            }
        )
    }

    /// Library navigation lands in the main window, so fullscreen closes first.
    private func navigate(_ body: (Track) -> Void) {
        guard let track = playback.stablePresentation.localTrack else { return }
        if surface == .fullscreen { onExit() }
        body(track)
    }
}

enum SkinSceneTopTrailingControls {
    static let types: [SkinSceneControl] = [.fullscreen, .lyricsToggle, .quickPanel]
    static let buttonSize: CGFloat = 32
    static let spacing: CGFloat = 12
    static let padding: CGFloat = 12

    static func width(surface: SkinSurface, providedControls: Set<SkinSceneControl>) -> Double {
        guard surface == .fullscreen else { return 0 }
        let count = types.filter { !providedControls.contains($0) }.count
        guard count > 0 else { return 0 }
        return Double(CGFloat(count) * buttonSize + CGFloat(count - 1) * spacing + padding)
    }
}

extension EnvironmentValues {
    @Entry var skinSceneTopTrailingControlsWidth: Double = 0
}
