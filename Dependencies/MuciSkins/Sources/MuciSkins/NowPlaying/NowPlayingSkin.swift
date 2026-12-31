//
//  NowPlayingSkin.swift
//  myPlayer2
//
//  kmgccc_player - Now Playing Skin Protocol
//

import MuciLyrics
import SwiftUI

public protocol NowPlayingSkin {
    public var descriptor: SkinDescriptor { get }
    public var scene: SkinScene? { get }
    public var parameterDefinitions: [SkinParameterDefinition] { get }

    func makeBackground(context: SkinContext) -> AnyView
    func makeArtwork(context: SkinContext) -> AnyView
    func makeOverlay(context: SkinContext) -> AnyView?
    
    /// Settings view for normal (now playing) mode
    public var settingsView: AnyView? { get }
    /// Settings view for fullscreen mode (independent from normal mode)
    public var fullscreenSettingsView: AnyView? { get }

    func releaseCachedResources() async
}

/// The App lyrics settings a skin actually reads on one surface.
public struct SkinLyricsSettingsUse: Equatable {
    /// Native lyric surface only.
    public var renderQuality = true
    public var highlight = true
    public var spring = true
    public var preview = true
    /// Lyric fonts, also read by scenes that draw their own lyrics.
    public var fonts = true
    /// The timing group; its overall advance moves every lyric clock.
    public var timing = true
    /// Lead-in and near-switch gap, unused by a scene that sets its own lyric lead.
    public var lineSwitchTiming = true

    init(renderQuality: Bool = true, highlight: Bool = true, spring: Bool = true, fonts: Bool = true,
         preview: Bool = true, timing: Bool = true, lineSwitchTiming: Bool = true) {
        self.renderQuality = renderQuality
        self.highlight = highlight
        self.spring = spring
        self.fonts = fonts
        self.preview = preview
        self.timing = timing
        self.lineSwitchTiming = lineSwitchTiming
    }
}

extension NowPlayingSkin {
    public var scene: SkinScene? { nil }
    public var parameterDefinitions: [SkinParameterDefinition] { [] }
    public var id: String { descriptor.id }
    public var name: String { descriptor.name }
    var detail: String { descriptor.detail }
    var systemImage: String { descriptor.systemImage }
    var isFullscreenCompatible: Bool { descriptor.surfaces.contains(.fullscreen) }
    var isNowPlayingCompatible: Bool { descriptor.surfaces.contains(.window) }
    public var sceneComponents: Set<String> { (self as? PackagedSkin)?.sceneComponents ?? [] }
    var fullscreenSceneComponents: Set<String> {
        (self as? PackagedSkin)?.fullscreenSceneComponents ?? sceneComponents
    }
    public var supportsFullscreenPlaybackControlsAutoHide: Bool {
        if descriptor.capabilities?.playbackControlsVisibility == .alwaysVisible { return false }
        if scene == nil { return true }
        guard let package = self as? PackagedSkin,
              let program = package.scenes.program(for: .fullscreen) else {
            return false
        }
        return program.root.readsPlaybackControlsAutoHide || program.root.hasUnmanagedMiniPlayer
    }
    /// Lyrics settings groups this skin keeps for itself (`font`, `highlight`, `spring`).
    public var lyricsSkinOwnedSettings: Set<String> {
        guard let allowed = (self as? PackagedSkin)?.lyricsUserSettings else { return [] }
        return NativeLyricsConfigurationMapper.userSettingGroups.subtracting(allowed)
    }

    /// Which App lyrics settings reach this skin on `surface`, so settings list only those.
    /// Built-in skins and skins without a scene use all of them.
    public func lyricsSettingsUse(on surface: SkinSurface) -> SkinLyricsSettingsUse {
        guard let package = self as? PackagedSkin,
              let mountsNative = package.sceneMountsNativeLyrics(on: surface) else { return .init() }
        let readsLyrics = mountsNative || package.sceneReadsLyrics(on: surface) == true
        // A scene that declares `lyricsLead` times its own line switches.
        let ownsLineLead = parameterDefinitions.contains { $0.id == "lyricsLead" }
        let owned = lyricsSkinOwnedSettings
        return .init(
            renderQuality: mountsNative,
            highlight: mountsNative && !owned.contains("highlight"),
            spring: mountsNative && !owned.contains("spring"),
            fonts: readsLyrics && !owned.contains("font"),
            preview: mountsNative,
            timing: readsLyrics,
            lineSwitchTiming: mountsNative || (readsLyrics && !ownsLineLead)
        )
    }

    public func releaseCachedResources() async {}

    public func makeBackground(context: SkinContext) -> AnyView {
        AnyView(UnifiedNowPlayingBackground(context: context))
    }

    public func makeArtwork(context: SkinContext) -> AnyView {
        AnyView(SkinArtworkComponent(snapshot: .init(context: context)))
    }

    public func makeOverlay(context: SkinContext) -> AnyView? {
        nil
    }

    public var settingsView: AnyView? {
        nil
    }

    public var fullscreenSettingsView: AnyView? {
        nil
    }
}
