import AppKit
import CoreAudio
import MelismaKit
import MelismaModel
import MotionKit
import SwiftUI

/// What the scene's lyric timeline was last loaded from.
/// Unchanged documents share storage, so comparing them costs nothing.
final class SkinLyricsLoadMemo {
    var timeline: ObjectIdentifier?
    var document: LyricsDocument?
    var timing: LyricsConfiguration.TimingBehavior?
    var duration: Double?
}

/// A scene-scoped adapter. The application services remain the owners of all facts.
struct SkinSceneFeeds: View {
    let data: SkinSceneData
    let program: SkinSceneProgram
    let snapshot: SkinSceneSnapshot
    let viewport: SkinViewport
    let parameters: [String: SkinParameterValue]
    @Environment(PlaybackCoordinator.self) private var playback
    @Environment(LEDMeterServiceProvider.self) private var meter
    @Environment(PlayerViewModel.self) private var player
    @Environment(AppSettings.self) private var settings
    @Environment(LibraryViewModel.self) private var library
    @Environment(UIStateViewModel.self) private var ui
    @EnvironmentObject private var theme: ThemeStore
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.motionTokens) private var motionTokens
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.skinSceneIsActive) private var active
    @Environment(\.skinSceneLyricsVisible) private var lyricsVisible
    @Environment(\.skinScenePresentation) private var presentation
    @Environment(\.skinSceneHostOverlays) private var overlays
    @Environment(\.skinPlaybackControlsAutoHideSeconds) private var playbackControlsAutoHide
    @Environment(\.skinResolvedFullscreenGlass) private var resolvedGlass
    @State private var audioLease = SkinSceneAudioLease()
    @State private var lyricsLoad = SkinLyricsLoadMemo()

    var body: some View {
        let domains = values
        Color.clear
            .onChange(of: domains, initial: true) { _, next in
                for (domain, values) in next { data.set(domain, values) }
                data.freezesTime = motionPolicy.resolving(accessibilityReduceMotion: reduceMotion) != .full
                data.motion = program.motion
                data.motionTokens = motionTokens
            }
            .onChange(of: audioKey, initial: true) { _, _ in updateAudio() }
            .task(id: lyricInputs) { await updateLyrics() }
            .onChange(of: playbackControlsIdleDelay, initial: true) { _, delay in
                data.setPlaybackControlsIdleDelay(delay)
            }
            .onDisappear {
                // Do not clear the idle delay here. SwiftUI can replace this
                // background during the first layout pass or a skin switch and
                // run the outgoing feed's onDisappear after the new feed armed
                // its timer; clearing then left the scene with no auto-hide
                // until the user changed the setting. A surface that really
                // loses auto-hide reports nil through `playbackControlsIdleDelay`.
                audioLease.stop(data.audio)
            }
            .overlay { SkinSceneClockFeed(data: data, role: viewport.surface == .window ? .main : .fullscreen, lead: lyricsLead) }
            .background { SkinSceneHostProbe(data: data) }
            .allowsHitTesting(false)
    }

    private var playbackControlsIdleDelay: Double? {
        guard active, program.root.readsPlaybackControlsAutoHide else { return nil }
        return playbackControlsAutoHide
    }

    /// A skin may move its own lyric clock ahead of the audio. `lyricsLead` is seconds, so a
    /// positive value shows a line before it is sung. The setting is scoped to this scene only;
    /// the native lyrics surface and other skins keep the app-wide offset.
    private var lyricsLead: Double {
        guard case .number(let value)? = parameters["lyricsLead"] else { return 0 }
        return min(2, max(-1, value))
    }

    /// The lyric font sizes the user set, relative to the surface's defaults (1 is the default).
    /// `lyrics.prefs.fontSize` already carries the fullscreen canvas scale and the embedded
    /// window's enlargement, so a skin that sizes type from the viewport reads these instead.
    private var fontScales: (main: Double, translation: Double) {
        if viewport.surface == .window {
            // The window lyrics' stored defaults (`lyricsFontSize`, `lyricsTranslationFontSize`).
            return (settings.lyricsFontSize / 32, settings.lyricsTranslationFontSize / 18)
        }
        let typography = settings.effectiveFullscreenLyricsTypography
        let base = FullscreenLyricsTypography.defaultValue(forFullscreenSkinID: settings.fullscreen.skinID)
        return (typography.mainFontSize / max(1, base.mainFontSize),
                typography.translationFontSize / max(1, base.translationFontSize))
    }

    /// A skin whose controls are always light draws on a dark stage, so it reads the night
    /// palette whatever the app's appearance.
    private var colorScheme: ColorScheme {
        presentation.controlForeground == .fixedLight ? .dark : theme.colorScheme
    }

    private var audioKey: String { "\(active)|\(snapshot.playback.isPlaying)|\(playback.stablePresentation.source)|\(meter.usesLiveExternalAudio)|\(data.audioReaders.isEmpty)" }

    private func updateAudio() {
        audioLease.update(data.audio, provider: meter, source: playback.stablePresentation.source,
                          active: active && !data.audioReaders.isEmpty, isPlaying: snapshot.playback.isPlaying, usesLED: true)
        data.audioAvailability = data.audio.availability.rawValue
    }

    private struct LyricInputs: Equatable {
        let timeline: ObjectIdentifier
        let revision: UInt64
        let surface: SkinSurface
        let title: String?
        let duration: Double
        let ownsLead: Bool
        let fontScale: Double
        let translationScale: Double
    }

    private var lyricInputs: LyricInputs {
        let duration = NativeLyricsSurfaceManager.shared.currentMediaDuration ?? playback.stablePresentation.duration
        return LyricInputs(timeline: ObjectIdentifier(data.lyricsTimeline),
                           revision: NativeLyricsSurfaceManager.shared.documentPublication.revision,
                           surface: viewport.surface, title: snapshot.track?.title,
                           duration: duration.isFinite && duration > 0 ? duration : 0,
                           ownsLead: parameters["lyricsLead"] != nil, fontScale: fontScales.main,
                           translationScale: fontScales.translation)
    }

    private func updateLyrics() async {
        guard program.domains.contains(.lyrics) || program.domains.contains(.lyricsTimeline) else { return }
        let manager = NativeLyricsSurfaceManager.shared
        let inputs = lyricInputs
        let document = await manager.documentForConsumers()
        guard !Task.isCancelled, inputs == lyricInputs else { return }
        let config = manager.configurationForConsumers(role: viewport.surface == .window ? .main : .fullscreen)
        var cueConfig = config
        // Setting leadIn to zero alone still leaves the adaptive *one second*
        // entrance for isolated lines. A scene like 字潮 owns its entire lead.
        if inputs.ownsLead { cueConfig.behavior.timing.isLeadInEnabled = false }
        let timing = cueConfig.behavior.timing
        if lyricsLoad.timeline != inputs.timeline || lyricsLoad.document != document
            || lyricsLoad.timing != timing || lyricsLoad.duration != inputs.duration {
            let cues: SkinLyricsCueSheet?
            if let document {
                cues = await SkinLyricsCueSheet.make(document: document, configuration: cueConfig,
                                                      mediaDuration: inputs.duration)
            } else {
                cues = nil
            }
            guard !Task.isCancelled, inputs == lyricInputs else { return }
            data.lyricsTimeline.load(cues, document: document, timing: timing)
            lyricsLoad.timeline = inputs.timeline
            lyricsLoad.document = document
            lyricsLoad.timing = timing
            lyricsLoad.duration = inputs.duration
        }
        let fontSize = config.typography.fontSize ?? 32
        let fontFamily = config.typography.fontFamily ?? LyricsFontDefaults.english
        let obscenityValue = config.content.obscenityFilter == .disabled
            ? "none"
            : config.content.obscenityFilter.rawValue
        var values: [String: SkinValue] = [
            "lyrics.available": .boolean(document != nil), "lyrics.availability": .text(document == nil ? "unavailable" : "available"),
            "lyrics.lineCount": .number(Double(data.lyricsTimeline.lines.count)), "lyrics.lines": .list(data.lyricsTimeline.lines),
            "lyrics.sourceTTML": .text(manager.currentTTML), "lyrics.title": .text(snapshot.track?.title ?? ""),
            "lyrics.duration": .number(inputs.duration),
            "lyrics.isWordTimed": .boolean(data.lyricsTimeline.lines.contains { $0[member: "isWordTimed"].isTruthy }),
            "lyrics.hasDuet": .boolean(data.lyricsTimeline.lines.contains { $0[member: "isDuet"].isTruthy }),
            "lyrics.timingMode": .text(!config.effects.forcesLineTiming && document?.effectiveTimingMode == .word ? "word" : "line"),
            "lyrics.prefs.showTranslation": .boolean(config.content.showsTranslation),
            "lyrics.prefs.showRomanization": .boolean(config.content.showsRomanization),
            "lyrics.prefs.showRuby": .boolean(config.content.showsRuby),
            "lyrics.prefs.fontSize": .number(fontSize),
            "lyrics.prefs.fontFamily": .text(fontFamily),
            "lyrics.prefs.translationFontSize": .number(config.typography.secondaryFontSize ?? fontSize * 0.55),
            "lyrics.prefs.fontFamilyCJK": .text(config.typography.cjkFontFamily ?? fontFamily),
            "lyrics.prefs.fontWeight": .text(Self.weightName(config.typography.fontWeight ?? .semibold)),
            "lyrics.prefs.translationFontFamily": .text(config.typography.secondaryFontFamily ?? LyricsFontDefaults.translation),
            "lyrics.prefs.translationFontWeight": .text(Self.weightName(config.typography.secondaryFontWeight)),
            "lyrics.prefs.fontScale": .number(fontScales.main),
            "lyrics.prefs.translationFontScale": .number(fontScales.translation),
            "lyrics.prefs.translationLanguage": .text(config.content.preferredTranslationLanguage ?? ""),
            "lyrics.prefs.romanizationLanguage": .text(config.content.preferredRomanizationLanguage ?? ""),
            "lyrics.prefs.obscenity": .text(obscenityValue),
            "lyrics.metadata": .record(document?.metadata.mapValues { .list($0.map(SkinValue.text)) } ?? [:]),
        ]
        // `lyrics.revision` (and the scene's `lyricsChange` event) advance only when what a
        // scene reads here changed, so a new palette re-renders no lyric reader.
        var previous = data.lyrics
        let revision = previous.removeValue(forKey: "lyrics.revision")
        values["lyrics.revision"] = previous == values && revision != nil
            ? revision : .number(max(Double(inputs.revision), (revision?.number() ?? -1) + 1))
        data.set(.lyrics, values)
    }

    /// Maps MelismaKit's CSS font weight (100...900) to a scene `weight` name.
    private static func weightName(_ value: LyricsFontWeight?) -> String {
        let css = Int(((value?.resolvedCSSWeight ?? 400) / 100).rounded()) * 100
        switch css {
        case ...100: return "ultralight"
        case 200: return "thin"
        case 300: return "light"
        case 400: return "regular"
        case 500: return "medium"
        case 600: return "semibold"
        case 700: return "bold"
        case 800: return "heavy"
        default: return "black"
        }
    }

    private var values: [SkinDataDomain: [String: SkinValue]] {
        let p = playback.stablePresentation
        let track = snapshot.track
        let _ = library.refreshTrigger
        let detail = p.source == .local ? p.localTrack.map { TrackDetailResolver.resolve(for: $0, libraryVM: library) } : nil
        var result: [SkinDataDomain: [String: SkinValue]] = [:]
        result[.params] = parameters.mapValues(SkinValue.init)
        result[.track] = [
            "track.hasTrack": .boolean(p.hasTrack), "track.id": .text(track?.id.uuidString ?? p.externalStableKey ?? ""),
            "track.title": .text(p.title), "track.artist": .text(p.artist), "track.album": .text(p.album ?? ""),
            "track.description": .text(detail?.text ?? ""), "track.descriptionSource": .text(detail?.source ?? ""),
            "track.descriptionAttribution": .text(detail?.attributionNote ?? ""),
            "track.duration": .number(p.duration), "track.source": .text(String(describing: p.source)), "track.emptyTitleKey": .text(p.emptyTitleKey),
            "track.external.rawTitle": .text(p.externalRawTitle ?? ""), "track.external.rawArtist": .text(p.externalRawArtist ?? ""),
            "track.external.rawAlbum": .text(p.externalRawAlbum ?? ""), "track.external.effectiveTitle": .text(p.externalEffectiveTitle ?? ""),
            "track.external.effectiveArtist": .text(p.externalEffectiveArtist ?? ""), "track.external.effectiveAlbum": .text(p.externalEffectiveAlbum ?? ""),
            "track.external.usesOverride": .boolean(p.externalUsesOverride), "track.external.matchConfidence": .number(p.externalMatchConfidence ?? 0),
            "track.external.connectionState": .text(p.externalConnectionState?.rawValue ?? ""),
            "track.external.lyricsStatusMessage": .text(p.externalLyricsStatusMessage ?? ""),
            "track.external.lyricsTimeOffset": .number((p.externalLyricsTimeOffsetMs ?? 0) / 1000),
            "track.metadataSources": .record(p.metadataSources.mapValues { .text($0) }),
            "track.hasMusicInfo": .boolean(p.musicEnrichment != nil),
            "track.audio": Self.audioProperties(p.localTrack?.audioProperties),
        ]
        let size = track?.artworkImage?.size ?? .zero
        result[.artwork] = [
            "artwork.available": .boolean(track?.artworkImage != nil), "artwork.identity": .text(p.artworkIdentity ?? ""),
            "artwork.checksum": .number(Double(track?.artworkChecksum ?? 0)), "artwork.isLoading": .boolean(p.isArtworkLoading),
            "artwork.width": .number(size.width), "artwork.height": .number(size.height), "artwork.aspectRatio": .number(size.width / max(1, size.height)),
            "artwork.hasMotion": .boolean(p.motionArtwork != nil), "artwork.hasTallMotion": .boolean(p.tallMotionArtwork != nil),
            "artwork.averageColor": .color(OKLCHColor(snapshot.theme.artworkAverageColor ?? .black)),
            "artwork.palette": .list(snapshot.theme.artworkPalette.map { .color(OKLCHColor($0)) }),
        ]
        result[.playback] = [
            "playback.isPlaying": .boolean(p.isPlaying), "playback.volume": .number(p.volume), "playback.duration": .number(p.duration),
            "playback.orderMode": .text(p.localPlaybackOrderMode?.rawValue ?? ""), "playback.appleMusicMode": .text(p.appleMusicPlaybackMode?.rawValue ?? ""),
            "playback.isLocal": .boolean(p.source == .local), "playback.canControl": .boolean(p.isControlEnabled),
            "playback.canSeek": .boolean(p.isSeekEnabled), "playback.canSetVolume": .boolean(p.isVolumeControlEnabled),
            "playback.canSetOrderMode": .boolean(p.isPlaybackModeControlEnabled), "playback.hasTrack": .boolean(p.hasTrack),
            "playback.audioOutputDelay": .number(p.audioOutputDelay),
        ]
        let scheme = colorScheme
        let palette = theme.semanticPalette(for: scheme)
        var colors = Dictionary(uniqueKeysWithValues: SkinThemeRoles.colorRoles.map { ($0.path, SkinValue.color(OKLCHColor($0.read(palette)))) })
        colors["theme.scheme"] = .text(scheme == .dark ? "dark" : "light")
        colors["theme.isDark"] = .boolean(scheme == .dark)
        colors["theme.accent"] = .color(OKLCHColor(theme.accentNSColor(for: scheme)))
        colors["theme.hasArtworkColor"] = .boolean(theme.hasArtworkThemeColor)
        colors["theme.palette"] = .list(snapshot.theme.artworkPalette.map { .color(OKLCHColor($0)) })
        colors["theme.averageColor"] = .color(OKLCHColor(snapshot.theme.artworkAverageColor ?? .black))
        colors["theme.spectrumColors"] = .list(snapshot.theme.spectrumArtworkColors.map { .color(OKLCHColor($0)) })
        colors["theme.artSwatches"] = .list(theme.artworkSwatches(for: scheme).map { .color(OKLCHColor($0)) })
        colors["theme.spectrumUsesDarkForeground"] = .boolean(snapshot.theme.spectrumUsesDarkForeground)
        colors["theme.artBackgroundIsUltraDark"] = .boolean(snapshot.theme.artBackgroundIsUltraDark)
        colors["theme.roles"] = Self.paletteRoles(palette)
        for strategy in SkinThemeRoles.foregroundStrategies {
            let foreground = FullscreenMiniPlayerForegroundStrategy.resolve(palette: palette, localArtworkPolarity: nil,
                hasArtworkThemeColor: theme.hasArtworkThemeColor, controlForeground: strategy, colorScheme: scheme,
                materialStyle: .normal, fullscreenArtBackgroundEnabled: settings.fullscreenArtBackgroundEnabled)
            let prefix = "theme.controlForeground.\(strategy.rawValue)."
            colors[prefix + "primary"] = .color(OKLCHColor(foreground.primary))
            colors[prefix + "secondary"] = .color(OKLCHColor(foreground.secondary))
            colors[prefix + "disabled"] = .color(OKLCHColor(foreground.disabled))
            colors[prefix + "pillTint"] = .color(OKLCHColor(foreground.pillTint))
        }
        colors["theme.readability.usesDarkForeground"] = .boolean(palette.readabilityProfile.usesDarkForeground)
        do {
            let analysis = theme.analysis
            for field in SkinThemeRoles.analysisFields { colors[field.path] = field.read(analysis) }
            colors["theme.readability.isNearMonochrome"] = .boolean(analysis.isNearMonochrome)
        }
        result[.theme] = colors
        result[.viewport] = [
            "viewport.width": .number(viewport.size.width), "viewport.height": .number(viewport.size.height),
            "viewport.w": .number(viewport.size.width), "viewport.h": .number(viewport.size.height),
            "viewport.min": .number(min(viewport.size.width, viewport.size.height)), "viewport.max": .number(max(viewport.size.width, viewport.size.height)),
            "viewport.aspect": .number(viewport.size.width / max(1, viewport.size.height)), "viewport.displayScale": .number(displayScale),
            "viewport.maximumRefreshRate": .number(Double(NSScreen.main?.maximumFramesPerSecond ?? 60)),
            "viewport.surface": .text(viewport.surface.rawValue), "viewport.fullscreenHost": .text(String(describing: viewport.fullscreenHost)),
            "viewport.isFullscreen": .boolean(viewport.surface == .fullscreen), "viewport.isDark": .boolean(scheme == .dark),
            "viewport.colorScheme": .text(scheme == .dark ? "dark" : "light"),
            // The app's own appearance, which a fixed-light skin's palette above never follows.
            "viewport.appIsDark": .boolean(theme.colorScheme == .dark),
            "viewport.appColorScheme": .text(theme.colorScheme == .dark ? "dark" : "light"),
            "viewport.reduceMotion": .boolean(reduceMotion), "viewport.reduceTransparency": .boolean(reduceTransparency),
            "viewport.increaseContrast": .boolean(contrast == .increased), "viewport.safeArea": .record([:]),
            "motion.speed": .number(MotionTokens.standard.emphasis.duration / max(0.001, motionTokens.emphasis.duration)),
        ]
        for token in MotionToken.allCases { result[.viewport]?["motion.\(token.rawValue)"] = .number(motionTokens[token].duration) }
        let miniPlayerReserve = SkinHostLayout.windowMiniPlayerReserve(
            measuredHeight: HomeWindowLayoutState.shared.miniPlayerFrameInWindow.height
        )
        let layout = SkinHostLayout.frames(size: viewport.size, surface: viewport.surface,
                                           lyricsVisible: lyricsVisible, presentation: presentation,
                                           miniPlayerReserve: miniPlayerReserve)
        result[.host] = ["host.isActive": .boolean(active), "host.lyricsVisible": .boolean(lyricsVisible),
                         "host.queueVisible": .boolean(ui.isWindowPlaybackQueueVisible),
                         "host.quickPanelVisible": .boolean(overlays.quickPanelVisible),
                         "host.detailVisible": .boolean(overlays.detailVisible),
                         "host.detail": overlays.detailValue,
                         "host.layout": SkinHostLayout.value(layout)]
        let fullscreen = viewport.surface == .fullscreen
        result[.prefs] = ["prefs.fullscreenDimming": .number(settings.fullscreenDimmingIntensity),
                          "prefs.artBackgroundEnabled": .boolean(fullscreen ? settings.fullscreenArtBackgroundEnabled : settings.nowPlayingArtBackgroundEnabled),
                          "prefs.artworkScale": .number(fullscreen ? settings.fullscreenArtworkScale : 1),
                          "prefs.hdrEnabled": .boolean(settings.audioVisualizationHDREnabled),
                          "prefs.playbackControlsAutoHide": .number(playbackControlsAutoHide ?? 0),
                          "prefs.miniPlayerAutoHide": .number(playbackControlsAutoHide ?? 0),
                          "prefs.lyricsRenderQuality": .text(String(settings.amllLyricsRenderQualityScale)),
                          "prefs.miniPlayerGlass": .text(Self.glassName(resolvedGlass.controls)),
                          "prefs.cassetteKmgLook": .boolean(UserDefaults.standard.bool(forKey: "skin.kmgcccCassette.showKmgLook"))]
        // Preference writes surface through the library refresh trigger.
        let _ = library.refreshTrigger
        let likeState = p.localTrack.map { library.preferenceStats(for: $0.id).manualLikeState } ?? ManualLikeState.none
        result[.like] = ["like.available": .boolean(p.localTrack != nil),
                         "like.isLiked": .boolean(likeState == .liked), "like.isDisliked": .boolean(likeState == .disliked),
                         "like.state": .text(likeState.rawValue)]
        result[.library] = ["library.playlists": .list(library.playlists.map { .record(["id": .text($0.id.uuidString), "name": .text($0.name)]) }),
                            "library.canEditTrack": .boolean(p.localTrack != nil)]
        let route = AudioDSPDeviceController.current
        let current = route?.currentDevice
        result[.output] = ["output.name": .text(current?.name ?? ""), "output.symbol": .text(current?.symbolName ?? "hifispeaker"),
                           "output.isBluetooth": .boolean(current.map { $0.transportType == kAudioDeviceTransportTypeBluetooth || $0.transportType == kAudioDeviceTransportTypeBluetoothLE } ?? false),
                           "output.followsSystem": .boolean(settings.audioOutputDeviceUID == nil),
                           "output.devices": .list((route?.devices ?? []).map { device in
                               .record(["id": .text(device.uid), "name": .text(device.name), "symbol": .text(device.symbolName),
                                        "isCurrent": .boolean(device.id == current?.id)])
                           })]
        if program.domains.contains(.queue) {
            let tracks = player.currentQueueTracks
            let currentID = player.currentTrack?.id
            let order = p.localPlaybackOrderMode ?? settings.playbackOrderMode
            result[.queue] = ["queue.count": .number(Double(tracks.count)),
                              "queue.position": .number(Double(player.currentQueueDisplayIndex ?? -1)),
                              "queue.upNext": .list(tracks.prefix(32).map { .record(["id": .text($0.id.uuidString), "title": .text($0.title), "artist": .text($0.artist)]) }),
                              "queue.available": .boolean(p.source == .local),
                              "queue.currentIndex": .number(Double(tracks.firstIndex { $0.id == currentID } ?? -1)),
                              "queue.title": .text(order == .shuffle ? "随机队列" : order == .repeatOne ? "单曲循环队列" : order == .stopAfterTrack ? "当前队列" : "播放列表"),
                              "queue.items": .list(tracks.prefix(1024).enumerated().map { index, track in
                                  .record(["id": .text(track.id.uuidString), "index": .number(Double(index)), "title": .text(track.title),
                                           "artist": .text(track.artist), "album": .text(track.album), "duration": .number(track.duration),
                                           "isCurrent": .boolean(track.id == currentID)])
                              })]
        }
        return result.filter { program.domains.contains($0.key) || $0.key == .params || $0.key == .viewport || $0.key == .host }
    }

    /// Lossless follows the codec (or container when the codec is unknown); hi-res is lossless
    /// above 48 kHz or at 24 bits and more.
    private static func audioProperties(_ properties: TrackAudioProperties?) -> SkinValue {
        guard let properties else { return .record([:]) }
        let codec = (properties.codec ?? properties.format ?? "").lowercased()
        let lossless = ["alac", "flac", "pcm", "lpcm", "wav", "wave", "aif", "aiff", "ape", "wavpack", "wv", "dsd", "dsf", "dff"]
            .contains { codec.contains($0) }
        let hiRes = lossless && ((properties.sampleRateHz ?? 0) > 48_000 || (properties.bitDepth ?? 0) >= 24)
        return .record([
            "format": .text(properties.format ?? ""), "codec": .text(properties.codec ?? ""),
            "bitrate": .number(Double(properties.bitrateKbps ?? 0)), "sampleRate": .number(Double(properties.sampleRateHz ?? 0)),
            "bitDepth": .number(Double(properties.bitDepth ?? 0)), "channels": .number(Double(properties.channelCount ?? 0)),
            "isLossless": .boolean(lossless), "isHiRes": .boolean(hiRes),
        ])
    }

    /// Preserve the palette's complete stored hierarchy, including future nested roles.
    private static func paletteRoles(_ value: Any) -> SkinValue {
        if let color = value as? NSColor { return .color(OKLCHColor(color)) }
        if let value = value as? Bool { return .boolean(value) }
        if let value = value as? Double { return .number(value) }
        if let value = value as? Float { return .number(Double(value)) }
        let mirror = Mirror(reflecting: value)
        guard mirror.displayStyle == .struct else { return .null }
        var result: [String: SkinValue] = [:]
        for child in mirror.children {
            guard let name = child.label, name != "analysis" else { continue }
            let role = paletteRoles(child.value)
            if role != .null { result[name] = role }
        }
        return .record(result)
    }

    private static func glassName(_ style: LiquidGlassPillMaterialStyle) -> String {
        switch style {
        case .clear: "clear"
        case .regular: "regular"
        case .normal: "normal"
        }
    }

}

/// Clock ticks only invalidate this invisible leaf, never the scene root or static siblings.
private struct SkinSceneClockFeed: View {
    let data: SkinSceneData
    let role: LyricsSurfaceRole
    let lead: Double
    @Environment(PlaybackCoordinator.self) private var playback
    var body: some View {
        let p = playback.presentation
        // `presentation` is rewritten only when content changes; elapsed time lives in the
        // coordinator's progress channel. Reading the presentation's time here left the scene
        // clock at its last content change after a seek or a skin switch.
        let progress = playback.playbackProgress
        let lyricsTime = playback.liveLyricsTime
        let playing = p.isPlaying, lyricsPlaying = p.effectiveLyricsIsPlaying
        let seek = playback.lyricsSeekRevision
        let sourceDelay = p.externalLyricsDelay
        let revision = NativeLyricsSurfaceManager.shared.documentPublication.revision
        let key: [Double] = [progress.currentTime, lyricsTime, playing ? 1 : 0, lyricsPlaying ? 1 : 0,
                             progress.duration, lead, sourceDelay, Double(seek), Double(revision)]
        Color.clear.onChange(of: key, initial: true) { _, _ in
            let manager = NativeLyricsSurfaceManager.shared
            let config = manager.configurationForConsumers(role: role)
            let now = Date.timeIntervalSinceReferenceDate
            // Palette-only publications do not restart a timeline. Paused seeks
            // and changes to only the track offset must still update immediately.
            let lyricOffset = lead - config.behavior.timing.skinTrackOffset
            let jump = seek != state.seek || lyricOffset != state.offset
            let jumpLyrics = jump || sourceDelay != state.sourceDelay || data.clock.duration != progress.duration
            if jumpLyrics || (data.clock.duration > 0 && abs(data.clock.position(at: now) - progress.currentTime) > 0.5) {
                data.seekRevision &+= 1
            }
            state.seek = seek; state.offset = lyricOffset
            state.sourceDelay = sourceDelay
            let lyricPosition = lyricsTime + lyricOffset
            data.clock.lyricsOffset = progress.currentTime - lyricPosition
            data.clock.updateLyrics(position: lyricsTime, isPlaying: lyricsPlaying, now: now,
                                    jump: jumpLyrics, documentShift: lyricOffset)
            data.clock.update(position: progress.currentTime, isPlaying: playing, duration: progress.duration, now: now, jump: jump)
            let running = playing && lyricsPlaying
            if data.lyricsRunning != running { data.lyricsRunning = running }
            data.updateFlow(playing: playing)
        }
    }

    /// Remember the inputs that warrant an immediate clock update without invalidating the view.
    @State private var state = Remembered()
    private final class Remembered {
        var seek = -1
        var offset = 0.0
        var sourceDelay = 0.0
    }
}
