//
//  SkinFullscreenCapabilities.swift
//  kmgccc_player
//
//  Declarative fullscreen host integration for skin packages, plus the single
//  resolver that turns the declaration and the user preference into the glass
//  material used by the host chrome, the Mini Player and the Quick Panel.
//

import MuciInterface
import MuciModels
import SwiftUI

/// What a skin package asks the fullscreen host to provide. Every field is
/// optional: an absent declaration keeps the host's conservative default, so
/// packages written before this capability existed keep loading.
public nonisolated struct SkinFullscreenCapabilities: Codable, Equatable, Sendable {
    enum MiniPlayerUse: String, Codable, Sendable {
        case none
        case native
    }

    enum GlassMode: String, Codable, Sendable {
        case userSelectable
        case fixed
    }

    enum PinnedGlass: String, Codable, Sendable {
        case clear
        case regular
        case normal

        var style: LiquidGlassPillMaterialStyle {
            switch self {
            case .clear: return .clear
            case .regular: return .regular
            case .normal: return .normal
            }
        }
    }

    enum PlaybackControlsVisibility: String, Codable, Sendable {
        case userSetting
        case alwaysVisible
    }

    /// Whether the scene mounts the built-in Mini Player. Runtime component
    /// inspection is still authoritative when the author omits this.
    var miniPlayer: MiniPlayerUse?
    /// `userSelectable` shows the material row and keeps the Quick Panel in
    /// step with the Mini Player; `fixed` hides the row and pins `pinnedGlass`.
    var miniPlayerGlass: GlassMode?
    var pinnedGlass: PinnedGlass?
    var playbackControlsVisibility: PlaybackControlsVisibility?

    var isDeclared: Bool {
        miniPlayer != nil
            || miniPlayerGlass != nil
            || pinnedGlass != nil
            || playbackControlsVisibility != nil
    }
}

/// The resolved material for one fullscreen surface.
public struct ResolvedFullscreenGlass: Equatable {
    /// Mini Player, bottom bar, capsules and volume HUD.
    public let controls: LiquidGlassPillMaterialStyle
    /// Quick Panel, queue and other transient host overlays.
    public let overlays: LiquidGlassPillMaterialStyle
    public let showsMaterialPicker: Bool
    let usesNativeMiniPlayer: Bool
}

extension NowPlayingSkin {
    /// Built-in renderers use the host Mini Player by definition; a scene skin
    /// uses it when its compiled scene mounts `control.miniPlayer`.
    public var usesBuiltInMiniPlayer: Bool {
        if let declared = descriptor.capabilities?.miniPlayer {
            if declared == .none { return false }
            if declared == .native { return true }
        }
        if scene == nil { return true }
        return fullscreenSceneComponents.contains("control.miniPlayer")
    }

    public var resolvedFullscreenGlass: ResolvedFullscreenGlass {
        FullscreenGlassResolver.resolve(
            skin: self,
            preference: AppSettings.shared.fullscreenMiniPlayerGlassMaterial
        )
    }
}

extension EnvironmentValues {
    /// Resolved once by the fullscreen host so every scene surface reads the
    /// same material decision instead of re-deriving it from settings.
    @Entry public var skinResolvedFullscreenGlass = ResolvedFullscreenGlass(
        controls: .regular,
        overlays: .regular,
        showsMaterialPicker: false,
        usesNativeMiniPlayer: false
    )
}

enum FullscreenGlassResolver {
    static func preferenceStyle(
        _ preference: AppSettings.FullscreenMiniPlayerGlassMaterial
    ) -> LiquidGlassPillMaterialStyle {
        preference == .normal ? .normal : .clear
    }

    /// Resolution order:
    /// 1. Built-in renderers keep the user preference.
    /// 2. A scene that does not mount the Mini Player always uses regular glass,
    ///    whatever any other skin or the global preference says.
    /// 3. A scene that mounts it follows the declaration; without one it gets a
    ///    fixed regular material and no user setting (conservative default).
    static func resolve(
        skin: any NowPlayingSkin,
        preference: AppSettings.FullscreenMiniPlayerGlassMaterial
    ) -> ResolvedFullscreenGlass {
        resolve(
            isBuiltIn: skin.scene == nil,
            usesNativeMiniPlayer: skin.fullscreenSceneComponents.contains("control.miniPlayer"),
            capabilities: skin.descriptor.capabilities,
            preference: preference
        )
    }

    /// Pure resolution, so the decision can be tested without a mounted scene.
    static func resolve(
        isBuiltIn: Bool,
        usesNativeMiniPlayer: Bool,
        capabilities: SkinFullscreenCapabilities?,
        preference: AppSettings.FullscreenMiniPlayerGlassMaterial
    ) -> ResolvedFullscreenGlass {
        let preferredStyle = preferenceStyle(preference)

        if isBuiltIn {
            return ResolvedFullscreenGlass(
                controls: preferredStyle,
                overlays: preferredStyle,
                showsMaterialPicker: true,
                usesNativeMiniPlayer: true
            )
        }

        if let declared = capabilities?.miniPlayer, declared == .none {
            return ResolvedFullscreenGlass(
                controls: .regular,
                overlays: .regular,
                showsMaterialPicker: false,
                usesNativeMiniPlayer: false
            )
        }
        let usesNative = usesNativeMiniPlayer || capabilities?.miniPlayer == .native

        guard usesNative else {
            return ResolvedFullscreenGlass(
                controls: .regular,
                overlays: .regular,
                showsMaterialPicker: false,
                usesNativeMiniPlayer: false
            )
        }

        switch capabilities?.miniPlayerGlass ?? .fixed {
        case .userSelectable:
            return ResolvedFullscreenGlass(
                controls: preferredStyle,
                overlays: preferredStyle,
                showsMaterialPicker: true,
                usesNativeMiniPlayer: true
            )
        case .fixed:
            let pinned = capabilities?.pinnedGlass?.style ?? .regular
            return ResolvedFullscreenGlass(
                controls: pinned,
                overlays: pinned,
                showsMaterialPicker: false,
                usesNativeMiniPlayer: true
            )
        }
    }
}
