//
//  AppSettings.swift
//  myPlayer2
//
//  kmgccc_player - App Settings Model
//  Uses AppStorage for persistent user preferences.
//

import Foundation
import PluginKit
import SwiftUI
import AppKit
import MuciAudio
import MuciBackgroundWork
import MuciTheme

public enum PlaybackOrderMode: String, CaseIterable, Identifiable {
    case sequence
    case shuffle
    case repeatOne
    case stopAfterTrack

    public var id: String { rawValue }
}

public enum PlaybackStartPolicy: Equatable {
    case useSavedMode
    case forceSequentialTemporary
    case forceShuffleTemporary

    public var isTemporaryOverride: Bool {
        switch self {
        case .useSavedMode:
            return false
        case .forceSequentialTemporary, .forceShuffleTemporary:
            return true
        }
    }

    public func resolvedMode(settings: AppSettings = .shared) -> PlaybackOrderMode {
        switch self {
        case .useSavedMode:
            return settings.playbackOrderMode
        case .forceSequentialTemporary:
            return .sequence
        case .forceShuffleTemporary:
            return .shuffle
        }
    }
}

public struct LyricSpringUserSettings: Equatable {
    public var enabled: Bool
    public var duration: Double
    public var bounce: Double
    public var dynamicDuration: Bool = AppSettings.defaultLyricDynamicSpringDurationEnabled
}

/// Typography used by fullscreen lyrics.
///
/// The global fullscreen typography remains separate from the optional
/// per-skin profiles so switching that mode never destroys either set of
/// user-edited values.
public struct FullscreenLyricsTypography: Codable, Equatable {
    public var mainFontNameZh: String
    public var mainFontNameEn: String
    public var translationFontName: String
    public var mainFontWeight: Int
    public var translationFontWeight: Int
    public var mainFontSize: Double
    public var translationFontSize: Double

    public nonisolated init(
        mainFontNameZh: String,
        mainFontNameEn: String,
        translationFontName: String,
        mainFontWeight: Int,
        translationFontWeight: Int,
        mainFontSize: Double,
        translationFontSize: Double
    ) {
        self.mainFontNameZh = mainFontNameZh
        self.mainFontNameEn = mainFontNameEn
        self.translationFontName = translationFontName
        self.mainFontWeight = mainFontWeight
        self.translationFontWeight = translationFontWeight
        self.mainFontSize = mainFontSize
        self.translationFontSize = translationFontSize
    }

    public static let defaultValue = FullscreenLyricsTypography(
        mainFontNameZh: LyricsFontDefaults.chinese,
        mainFontNameEn: LyricsFontDefaults.english,
        translationFontName: LyricsFontDefaults.translation,
        mainFontWeight: 700,
        translationFontWeight: 600,
        mainFontSize: 53,
        translationFontSize: 25
    )

    /// Shipped defaults for the fullscreen skins with dedicated typography.
    /// The cover, disc and cassette skins share one preset; Panorama and
    /// Apple style each own their sizes and weights.
    public static func defaultValue(forFullscreenSkinID skinID: String) -> Self {
        AppSettings.surroundings.skinDefaults(skinID)?.typography ?? Self.defaultValue
    }

    /// Defaults written by previous per-skin typography implementations.
    /// They are recognized only during the one-time upgrade so a genuinely
    /// customized profile is not overwritten.
    static func previousDefaultValues(forFullscreenSkinID skinID: String) -> [Self] {
        // Profiles generated from the defaults shipped before this preset.
        // The English family is written out literally: `LyricsFontDefaults.english`
        // now names the new default and would no longer match stored values.
        let legacyEnglish = "Inter"
        let legacyGlobalDefaults = Self(
            mainFontNameZh: LyricsFontDefaults.chinese,
            mainFontNameEn: legacyEnglish,
            translationFontName: LyricsFontDefaults.translation,
            mainFontWeight: 700,
            translationFontWeight: 600,
            mainFontSize: 53,
            translationFontSize: 25
        )
        let legacyCoverTypography = Self(
            mainFontNameZh: LyricsFontDefaults.skinChinese,
            mainFontNameEn: LyricsFontDefaults.skinEnglish,
            translationFontName: LyricsFontDefaults.skinTranslation,
            mainFontWeight: 600,
            translationFontWeight: 600,
            mainFontSize: 64,
            translationFontSize: 24
        )
        var legacyBackdropTypography = legacyGlobalDefaults
        legacyBackdropTypography.mainFontWeight = 100
        legacyBackdropTypography.translationFontWeight = 300
        var legacyBackdropLightTypography = legacyGlobalDefaults
        legacyBackdropLightTypography.mainFontWeight = 100
        legacyBackdropLightTypography.translationFontWeight = 100
        switch skinID {
        case "coverLed":
            return [
                legacyCoverTypography,
                Self(
                    mainFontNameZh: LyricsFontDefaults.skinChinese,
                    mainFontNameEn: legacyEnglish,
                    translationFontName: LyricsFontDefaults.skinTranslation,
                    mainFontWeight: 700,
                    translationFontWeight: 600,
                    mainFontSize: 56,
                    translationFontSize: 27
                )
            ]
        case "rotatingCover":
            return [
                legacyCoverTypography,
                Self(
                    mainFontNameZh: LyricsFontDefaults.skinChinese,
                    mainFontNameEn: legacyEnglish,
                    translationFontName: LyricsFontDefaults.skinTranslation,
                    mainFontWeight: 600,
                    translationFontWeight: 500,
                    mainFontSize: 54,
                    translationFontSize: 25
                )
            ]
        case "kmgccc.cassette":
            return [
                legacyCoverTypography,
                Self(
                    mainFontNameZh: LyricsFontDefaults.skinChinese,
                    mainFontNameEn: legacyEnglish,
                    translationFontName: LyricsFontDefaults.skinTranslation,
                    mainFontWeight: 700,
                    translationFontWeight: 600,
                    mainFontSize: 52,
                    translationFontSize: 24
                )
            ]
        case "appleStyle":
            return [legacyGlobalDefaults]
        case "fullscreen.coverGradientBlur":
            return [
                legacyBackdropTypography,
                legacyBackdropLightTypography,
                Self(
                    mainFontNameZh: LyricsFontDefaults.skinChinese,
                    mainFontNameEn: LyricsFontDefaults.skinEnglish,
                    translationFontName: LyricsFontDefaults.skinTranslation,
                    mainFontWeight: 100,
                    translationFontWeight: 100,
                    mainFontSize: 64,
                    translationFontSize: 24
                )
            ]
        default:
            return []
        }
    }
}

extension Notification.Name {
    public static let lyricSpringSettingsDidSettle = Notification.Name("kmgccc_player.lyricSpringSettingsDidSettle")
    public static let lyricHighlightModeDidChange = Notification.Name("kmgccc_player.lyricHighlightModeDidChange")
    public static let volumeControlTargetDidChange = Notification.Name("kmgccc_player.volumeControlTargetDidChange")
    /// A choice that background scheduling reads has changed.
    public static let backgroundWorkSettingsDidChange = Notification.Name("kmgccc_player.backgroundWorkSettingsDidChange")
    public static let menuBarSettingsDidChange = Notification.Name("kmgccc_player.menuBarSettingsDidChange")
    public static let dockIconVisibilityDidChange = Notification.Name("kmgccc_player.dockIconVisibilityDidChange")
}

/// Observable app settings using AppStorage for persistence.
@Observable
public final class AppSettings {

    // MARK: - Singleton

    public static let shared = AppSettings()

    /// Set once, before `shared` is first used. Its initial migration already
    /// needs the skins, so a missing value stops the launch instead of
    /// writing the wrong defaults.
    public static var surroundings: AppSettingsSurroundings {
        get {
            guard let installed = installedSurroundings else {
                preconditionFailure("AppSettings was used before its surroundings were set")
            }
            return installed
        }
        set { installedSurroundings = newValue }
    }
    private static var installedSurroundings: AppSettingsSurroundings?
    public static let defaultVolume: Double = 0.8

    /// Shared with view leaves that observe the motion-artwork switch directly.
    public static let motionArtworkEnabledDefaultsKey = "motionArtworkEnabled"
    nonisolated static let motionArtworkFetchEnabledDefaultsKey = "motionArtworkFetchEnabled"

    /// Read off the main actor by the enrichment pipeline before any automatic
    /// motion download. Manual choices and explicit batch requests ignore it.
    public nonisolated static var isMotionArtworkFetchEnabled: Bool {
        UserDefaults.standard.object(forKey: motionArtworkFetchEnabledDefaultsKey) as? Bool ?? true
    }

    // MARK: - Localization Settings

    enum Language: String, CaseIterable {
        case auto
        case en
        case zhHans = "zh-Hans"

        var title: String {
            switch self {
            case .auto: return NSLocalizedString("settings.language.auto", comment: "")
            case .en: return NSLocalizedString("settings.language.en", comment: "")
            case .zhHans: return NSLocalizedString("settings.language.zh", comment: "")
            }
        }

        var locale: Locale {
            switch self {
            case .en: return Locale(identifier: "en")
            case .zhHans: return Locale(identifier: "zh-Hans")
            case .auto:
                // Use the first preferred localization if possible, or current system locale
                if let preferred = Bundle.main.preferredLocalizations.first {
                    return Locale(identifier: preferred)
                }
                return .current
            }
        }
    }

    @ObservationIgnored
    private let _languageStore = UserDefaults.standard

    var language: Language {
        get {
            access(keyPath: \.language)
            return Language(rawValue: UserDefaults.standard.string(forKey: "language") ?? "")
                ?? .auto
        }
        set {
            withMutation(keyPath: \.language) {
                UserDefaults.standard.set(newValue.rawValue, forKey: "language")
            }
        }
    }

    // MARK: - Audio Settings

    public enum VolumeControlTarget: String, CaseIterable, Identifiable, Sendable {
        case app = "app"
        case system = "system"

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .app: return "应用音量"
            case .system: return "系统音量"
            }
        }
    }

    private enum AudioKeys {
        static let volumeControlTarget = "volumeControlTarget"
        static let didMigrateVolumeTargetToSystem = "didMigrateVolumeControlTargetToSystem"
    }

    /// Master volume (0.0 to 1.0)
    @ObservationIgnored
    @AppStorage("volume") public var volume: Double = AppSettings.defaultVolume

    /// Volume control target (app or system).
    public var volumeControlTarget: VolumeControlTarget {
        get {
            access(keyPath: \.volumeControlTarget)
            if !UserDefaults.standard.bool(forKey: AudioKeys.didMigrateVolumeTargetToSystem) {
                UserDefaults.standard.set(true, forKey: AudioKeys.didMigrateVolumeTargetToSystem)
                UserDefaults.standard.set(VolumeControlTarget.system.rawValue, forKey: AudioKeys.volumeControlTarget)
                return .system
            }
            let raw = UserDefaults.standard.string(forKey: AudioKeys.volumeControlTarget)
                ?? VolumeControlTarget.system.rawValue
            return VolumeControlTarget(rawValue: raw) ?? .system
        }
        set {
            UserDefaults.standard.set(true, forKey: AudioKeys.didMigrateVolumeTargetToSystem)
            withMutation(keyPath: \.volumeControlTarget) {
                UserDefaults.standard.set(newValue.rawValue, forKey: AudioKeys.volumeControlTarget)
            }
            NotificationCenter.default.post(
                name: .volumeControlTargetDidChange,
                object: nil
            )
        }
    }

    // MARK: - LED Meter Settings

    private enum LEDKeys {
        static let ledCount = "ledCount"
        static let ledBrightnessLevels = "ledBrightnessLevels"
    }

    /// Number of LEDs (default 11)
    public var ledCount: Int {
        get {
            access(keyPath: \.ledCount)
            let val = UserDefaults.standard.integer(forKey: LEDKeys.ledCount)
            return val == 0 ? LEDDefaults.ledCount : val
        }
        set {
            withMutation(keyPath: \.ledCount) {
                UserDefaults.standard.set(newValue, forKey: LEDKeys.ledCount)
            }
        }
    }

    /// Brightness levels per LED (default 5)
    public var ledBrightnessLevels: Int {
        get {
            access(keyPath: \.ledBrightnessLevels)
            let val = UserDefaults.standard.integer(forKey: LEDKeys.ledBrightnessLevels)
            return val == 0 ? LEDDefaults.levels : val
        }
        set {
            withMutation(keyPath: \.ledBrightnessLevels) {
                UserDefaults.standard.set(newValue, forKey: LEDKeys.ledBrightnessLevels)
            }
        }
    }

    /// LED sensitivity is now fixed; UI control was removed and the value is sourced from LEDDefaults.
    public var ledSensitivity: Float { LEDDefaults.sensitivity }

    /// LED cutoff frequency is now fixed; UI control was removed and the value is sourced from LEDDefaults.
    public var ledCutoffHz: Double { LEDDefaults.cutoffHz }

    /// LED response speed is now fixed; UI control was removed and the value is sourced from LEDDefaults.
    public var ledSpeed: Double { LEDDefaults.speed }

    /// LED publish rate is now fixed; UI control was removed and the value is sourced from LEDDefaults.
    public var ledTargetHz: Int { LEDDefaults.targetHz }

    // MARK: - Deprecated LED parameters (kept for storage compatibility, no longer used by algorithm)

    /// Deprecated: pre-gain was replaced by internal perceptual curve.
    @ObservationIgnored
    @AppStorage("ledPreGain") var ledPreGain: Double = 1.0

    /// Deprecated: transient boost removed from LED algorithm.
    @ObservationIgnored
    @AppStorage("ledTransientThreshold") var ledTransientThreshold: Double = 12.0

    /// Deprecated: transient boost removed from LED algorithm.
    @ObservationIgnored
    @AppStorage("ledTransientIntensity") var ledTransientIntensity: Double = 4.0

    /// Deprecated: transient boost removed from LED algorithm.
    @ObservationIgnored
    @AppStorage("ledTransientCutoffHz") var ledTransientCutoffHz: Double = 60.0

    

    // MARK: - Appearance Settings

    public enum AppearanceMode: String, CaseIterable {
        case system
        case light
        case dark
    }

    public enum ManualAppearance: String, CaseIterable {
        case light
        case dark
    }

    public enum ArtworkTintMode: String, CaseIterable, Identifiable, Hashable {
        case simple
        case dynamic
        case rich

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .simple: return "简洁"
            case .dynamic: return "动态"
            case .rich: return "丰富"
            }
        }

        var usesGlobalArtworkTint: Bool { self != .simple }
    }

    public enum LyricsBackgroundMode: String, CaseIterable, Identifiable {
        case clear
        case sidebar

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .clear: return "磨砂玻璃"
            case .sidebar: return "液态玻璃"
            }
        }
    }

    public enum HomeCardMaterialMode: String, CaseIterable, Identifiable {
        case solid
        case frostedGlass
        case liquidGlass

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .solid: return "普通"
            case .frostedGlass: return "磨砂玻璃"
            case .liquidGlass: return "液态玻璃"
            }
        }
    }

    private enum AppearanceKeys {
        static let artworkTintMode = "artworkTintMode"
        static let globalArtworkTintEnabled = "globalArtworkTintEnabled"
        static let audioVisualizationHDREnabled = "audioVisualizationHDREnabled"
        static let motionArtworkEnabled = AppSettings.motionArtworkEnabledDefaultsKey
        static let dockProgressVisible = "dockProgressVisible"
        static let trackAudioQualityVisible = "trackAudioQualityVisible"
        static let followSystemAppearance = "followSystemAppearance"
        static let manualAppearance = "manualAppearance"
        static let lyricsBackgroundMode = "lyricsBackgroundMode"
        static let homeCardMaterialMode = "homeCardMaterialMode"
        static let homeSectionOrder = "homeSectionOrder"
        static let homeMottoText = "homeMottoText"
        static let homeMottoTranslation = "homeMottoTranslation"
        static let homeMottoNote = "homeMottoNote"
    }

    private enum ImportKeys {
        static let deferImportEnrichment = "deferImportEnrichment"
    }

    private enum AutomationKeys {
        static let endpointEnabled = "automationEndpointEnabled"
        static let mcpEnabled = "automationMCPEnabled"
        static let cliEnabled = "automationCLIEnabled"
    }

    public enum MenuBarIconStyle: String, CaseIterable, Identifiable, Codable, Sendable {
        case nymphaea
        case wordmark
        case spectrum
        /// Text only. Cannot be combined with `MenuBarDisplayMode.iconOnly`.
        case hidden = "none"

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .nymphaea: return "Nymphaea"
            case .wordmark: return "Muci"
            case .spectrum: return "频谱"
            case .hidden: return "无"
            }
        }
    }

    public enum MenuBarNymphaeaStyle: String, CaseIterable, Identifiable, Codable, Sendable {
        case line
        case fill

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .line: return "线条"
            case .fill: return "填充"
            }
        }
    }

    public enum MenuBarNymphaeaColorMode: String, CaseIterable, Identifiable, Codable, Sendable {
        case monochrome
        case dualTone

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .monochrome: return "单色"
            case .dualTone: return "双色"
            }
        }
    }

    /// What the dot of the Nymphaea mark does while music plays.
    public enum MenuBarNymphaeaDotEffect: String, CaseIterable, Identifiable, Codable, Sendable {
        case none
        case audio
        case breathing

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .none: return "无"
            case .audio: return "音频"
            case .breathing: return "呼吸"
            }
        }
    }

    public enum MenuBarSpectrumColorMode: String, CaseIterable, Identifiable, Codable, Sendable {
        case monochrome
        case artwork

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .monochrome: return "单色"
            case .artwork: return "封面"
            }
        }
    }

    public enum MenuBarDisplayMode: String, CaseIterable, Identifiable, Codable, Sendable {
        case iconOnly
        case songTitle
        case lyrics

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .iconOnly: return "仅标识"
            case .songTitle: return "歌曲名称"
            case .lyrics: return "实时歌词"
            }
        }
    }

    public static let menuBarMaxTextWidthRange: ClosedRange<Double> = 96...320
    public static let defaultMenuBarMaxTextWidth: Double = 180

    private enum MenuBarKeys {
        static let enabled = "menuBarEnabled"
        static let iconStyle = "menuBarIconStyle"
        static let lastVisibleIconStyle = "menuBarLastVisibleIconStyle"
        static let nymphaeaStyle = "menuBarNymphaeaStyle"
        static let nymphaeaColorMode = "menuBarNymphaeaColorMode"
        static let nymphaeaDotEffect = "menuBarNymphaeaDotEffect"
        static let wordmarkColorMode = "menuBarWordmarkColorMode"
        static let wordmarkAudioReactiveEnabled = "menuBarWordmarkAudioReactiveEnabled"
        static let spectrumAudioReactiveEnabled = "menuBarSpectrumAudioReactiveEnabled"
        static let spectrumColorMode = "menuBarSpectrumColorMode"
        static let displayMode = "menuBarDisplayMode"
        static let lastTextDisplayMode = "menuBarLastTextDisplayMode"
        static let maxTextWidth = "menuBarMaxTextWidth"
        static let fixedWidthEnabled = "menuBarFixedWidthEnabled"
        static let capsuleBackgroundEnabled = "menuBarCapsuleBackgroundEnabled"
        static let trackChangeBannerEnabled = "menuBarTrackChangeBannerEnabled"
        static let showDockIcon = "menuBarShowDockIcon"
    }

    private enum BackgroundWorkKeys {
        static let preparationEnabled = "backgroundPreparationEnabled"
        static let pacing = "backgroundPacingMode"
        static let disabledDomains = "backgroundDisabledDomains"
    }

    private enum PlaybackOrderKeys {
        static let mode = "playbackOrderMode"
        static let shuffleEnabled = "shuffleEnabled"
        static let repeatMode = "repeatMode"
        static let stopAfterTrack = "stopAfterTrack"
    }

    // MARK: - Songs of Music Servers

    private enum ServerSongKeys {
        static let quality = "serverSongStreamQuality"
        static let cacheGigabytes = "serverSongCacheGigabytes"
        static let downloadsLiked = "serverSongDownloadsLiked"
        static let removesGone = "serverSongRemovesGone"
        static let mergesVersions = "serverSongMergesVersions"
    }

    /// What the listener asked for; each server is asked for what it has closest to it.
    public var serverSongStreamQuality: StreamQuality {
        get {
            access(keyPath: \.serverSongStreamQuality)
            guard let saved = UserDefaults.standard.dictionary(forKey: ServerSongKeys.quality), let id = saved["id"] as? String else { return .original }
            return StreamQuality(id: id, kilobitsPerSecond: saved["kbps"] as? Int)
        }
        set {
            withMutation(keyPath: \.serverSongStreamQuality) {
                var saved: [String: Any] = ["id": newValue.id]
                saved["kbps"] = newValue.kilobitsPerSecond
                UserDefaults.standard.set(saved, forKey: ServerSongKeys.quality)
            }
        }
    }

    /// The versions a server has of one song are shown as one.
    public var serverSongMergesVersions: Bool {
        get {
            access(keyPath: \.serverSongMergesVersions)
            return UserDefaults.standard.object(forKey: ServerSongKeys.mergesVersions) as? Bool ?? true
        }
        set {
            withMutation(keyPath: \.serverSongMergesVersions) {
                UserDefaults.standard.set(newValue, forKey: ServerSongKeys.mergesVersions)
            }
        }
    }

    public static let serverSongCacheRange: ClosedRange<Double> = 0...500

    /// Room for songs kept after they were heard.
    public var serverSongCacheGigabytes: Double {
        get {
            access(keyPath: \.serverSongCacheGigabytes)
            let stored = UserDefaults.standard.object(forKey: ServerSongKeys.cacheGigabytes) as? Double ?? 1
            return min(max(stored, Self.serverSongCacheRange.lowerBound), Self.serverSongCacheRange.upperBound)
        }
        set {
            withMutation(keyPath: \.serverSongCacheGigabytes) {
                UserDefaults.standard.set(newValue, forKey: ServerSongKeys.cacheGigabytes)
            }
        }
    }

    public var serverSongCacheBytes: Int64 { Int64(serverSongCacheGigabytes * Double(1 << 30)) }

    public var downloadsLikedSongs: Bool {
        get {
            access(keyPath: \.downloadsLikedSongs)
            return UserDefaults.standard.object(forKey: ServerSongKeys.downloadsLiked) as? Bool ?? true
        }
        set {
            withMutation(keyPath: \.downloadsLikedSongs) {
                UserDefaults.standard.set(newValue, forKey: ServerSongKeys.downloadsLiked)
            }
        }
    }

    /// Songs a server no longer has leave the library as well.
    public var removesGoneServerSongs: Bool {
        get {
            access(keyPath: \.removesGoneServerSongs)
            return UserDefaults.standard.bool(forKey: ServerSongKeys.removesGone)
        }
        set {
            withMutation(keyPath: \.removesGoneServerSongs) {
                UserDefaults.standard.set(newValue, forKey: ServerSongKeys.removesGone)
            }
        }
    }

    /// Songs heard in other players are kept for good, not only in the cache.
    public var keepsExternalPlays: Bool {
        get {
            access(keyPath: \.keepsExternalPlays)
            return UserDefaults.standard.object(forKey: "keepsExternalPlays") as? Bool ?? true
        }
        set {
            withMutation(keyPath: \.keepsExternalPlays) {
                UserDefaults.standard.set(newValue, forKey: "keepsExternalPlays")
            }
        }
    }

    // MARK: - Background Work Settings

    /// Master switch for idle preparation and preloading. Work the listener
    /// asks for, and what volume normalization needs for the playing and
    /// next song, is not affected.
    public var backgroundPreparationEnabled: Bool {
        get {
            access(keyPath: \.backgroundPreparationEnabled)
            let defaults = UserDefaults.standard
            if defaults.object(forKey: BackgroundWorkKeys.preparationEnabled) == nil { return true }
            return defaults.bool(forKey: BackgroundWorkKeys.preparationEnabled)
        }
        set {
            withMutation(keyPath: \.backgroundPreparationEnabled) {
                UserDefaults.standard.set(newValue, forKey: BackgroundWorkKeys.preparationEnabled)
            }
            NotificationCenter.default.post(name: .backgroundWorkSettingsDidChange, object: nil)
        }
    }

    public var backgroundPacingMode: BackgroundPacingMode {
        get {
            access(keyPath: \.backgroundPacingMode)
            let raw = UserDefaults.standard.string(forKey: BackgroundWorkKeys.pacing)
            return raw.flatMap(BackgroundPacingMode.init(rawValue:)) ?? .gentle
        }
        set {
            withMutation(keyPath: \.backgroundPacingMode) {
                UserDefaults.standard.set(newValue.rawValue, forKey: BackgroundWorkKeys.pacing)
            }
            NotificationCenter.default.post(name: .backgroundWorkSettingsDidChange, object: nil)
        }
    }

    /// Domains the listener switched off on the background tasks page.
    public var backgroundDisabledDomains: Set<BackgroundWorkDomain> {
        get {
            access(keyPath: \.backgroundDisabledDomains)
            let raw = UserDefaults.standard.stringArray(forKey: BackgroundWorkKeys.disabledDomains) ?? []
            return Set(raw.compactMap(BackgroundWorkDomain.init(rawValue:)))
        }
        set {
            withMutation(keyPath: \.backgroundDisabledDomains) {
                UserDefaults.standard.set(newValue.map(\.rawValue).sorted(), forKey: BackgroundWorkKeys.disabledDomains)
            }
            NotificationCenter.default.post(name: .backgroundWorkSettingsDidChange, object: nil)
        }
    }

    public var backgroundWorkConfiguration: BackgroundWorkConfiguration {
        BackgroundWorkConfiguration(
            preparationEnabled: backgroundPreparationEnabled,
            pacing: backgroundPacingMode,
            disabledDomains: backgroundDisabledDomains
        )
    }

    // MARK: - Automation Settings

    /// Enables the local App-owned automation endpoint used by MCP, CLI and
    /// future in-process Agent callers. Existing installations stay enabled
    /// when this key is absent so the automation feature is backwards compatible.
    public var automationEndpointEnabled: Bool {
        get {
            access(keyPath: \.automationEndpointEnabled)
            if UserDefaults.standard.object(forKey: AutomationKeys.endpointEnabled) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: AutomationKeys.endpointEnabled)
        }
        set {
            withMutation(keyPath: \.automationEndpointEnabled) {
                UserDefaults.standard.set(newValue, forKey: AutomationKeys.endpointEnabled)
            }
        }
    }

    /// Allows the MCP stdio adapter to invoke the local endpoint.
    public var automationMCPEnabled: Bool {
        get {
            access(keyPath: \.automationMCPEnabled)
            if UserDefaults.standard.object(forKey: AutomationKeys.mcpEnabled) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: AutomationKeys.mcpEnabled)
        }
        set {
            withMutation(keyPath: \.automationMCPEnabled) {
                UserDefaults.standard.set(newValue, forKey: AutomationKeys.mcpEnabled)
            }
        }
    }

    /// Allows the bundled CLI and local scripts to invoke the endpoint.
    public var automationCLIEnabled: Bool {
        get {
            access(keyPath: \.automationCLIEnabled)
            if UserDefaults.standard.object(forKey: AutomationKeys.cliEnabled) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: AutomationKeys.cliEnabled)
        }
        set {
            withMutation(keyPath: \.automationCLIEnabled) {
                UserDefaults.standard.set(newValue, forKey: AutomationKeys.cliEnabled)
            }
        }
    }

    /// How artwork colors affect global UI and song rows.
    /// Existing installations retain their former on/off choice on first read.
    public var artworkTintMode: ArtworkTintMode {
        get {
            access(keyPath: \.artworkTintMode)
            let defaults = UserDefaults.standard
            if let storedValue = defaults.string(forKey: AppearanceKeys.artworkTintMode),
               let mode = ArtworkTintMode(rawValue: storedValue) {
                return mode
            }

            if let legacyValue = defaults.object(forKey: AppearanceKeys.globalArtworkTintEnabled) as? Bool {
                return legacyValue ? .dynamic : .simple
            }

            return .dynamic
        }
        set {
            withMutation(keyPath: \.artworkTintMode) {
                let defaults = UserDefaults.standard
                defaults.set(newValue.rawValue, forKey: AppearanceKeys.artworkTintMode)
                defaults.removeObject(forKey: AppearanceKeys.globalArtworkTintEnabled)
            }
            // Per-song colours are idle work in rich mode.
            NotificationCenter.default.post(name: .backgroundWorkSettingsDidChange, object: nil)
        }
    }

    /// Compatibility view of the former switch. Rich mode keeps the global
    /// artwork tint and adds per-song colors in lists.
    public var globalArtworkTintEnabled: Bool {
        get { artworkTintMode.usesGlobalArtworkTint }
        set { artworkTintMode = newValue ? .dynamic : .simple }
    }

    /// Whether audio visualization (spectrum / LED) renders in HDR high dynamic range.
    public var audioVisualizationHDREnabled: Bool {
        get {
            access(keyPath: \.audioVisualizationHDREnabled)
            if UserDefaults.standard.object(forKey: AppearanceKeys.audioVisualizationHDREnabled) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: AppearanceKeys.audioVisualizationHDREnabled)
        }
        set {
            withMutation(keyPath: \.audioVisualizationHDREnabled) {
                UserDefaults.standard.set(
                    newValue,
                    forKey: AppearanceKeys.audioVisualizationHDREnabled
                )
            }
        }
    }

    /// Whether library motion artwork plays in any surface. Hiding it never
    /// touches the stored assets; static artwork is shown instead.
    public var motionArtworkEnabled: Bool {
        get {
            access(keyPath: \.motionArtworkEnabled)
            if UserDefaults.standard.object(forKey: AppearanceKeys.motionArtworkEnabled) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: AppearanceKeys.motionArtworkEnabled)
        }
        set {
            withMutation(keyPath: \.motionArtworkEnabled) {
                UserDefaults.standard.set(
                    newValue,
                    forKey: AppearanceKeys.motionArtworkEnabled
                )
            }
        }
    }

    /// Whether motion artwork is downloaded automatically during playback and
    /// idle completion. Turning it off keeps saved assets.
    public var motionArtworkFetchEnabled: Bool {
        get {
            access(keyPath: \.motionArtworkFetchEnabled)
            return Self.isMotionArtworkFetchEnabled
        }
        set {
            withMutation(keyPath: \.motionArtworkFetchEnabled) {
                UserDefaults.standard.set(
                    newValue,
                    forKey: Self.motionArtworkFetchEnabledDefaultsKey
                )
            }
        }
    }

    public var sidebarSetBarConfiguration: SidebarSetBarConfiguration {
        get {
            access(keyPath: \.sidebarSetBarConfiguration)
            guard let data = UserDefaults.standard.data(forKey: SidebarSetBarConfiguration.defaultsKey),
                  let configuration = try? JSONDecoder().decode(SidebarSetBarConfiguration.self, from: data)
            else { return .defaultValue }
            return configuration
        }
        set {
            guard let data = try? JSONEncoder().encode(newValue) else { return }
            withMutation(keyPath: \.sidebarSetBarConfiguration) {
                UserDefaults.standard.set(data, forKey: SidebarSetBarConfiguration.defaultsKey)
            }
        }
    }

    /// Whether song lists show each song's audio quality. Off by default.
    public var trackAudioQualityVisible: Bool {
        get {
            access(keyPath: \.trackAudioQualityVisible)
            return UserDefaults.standard.bool(forKey: AppearanceKeys.trackAudioQualityVisible)
        }
        set {
            withMutation(keyPath: \.trackAudioQualityVisible) {
                UserDefaults.standard.set(newValue, forKey: AppearanceKeys.trackAudioQualityVisible)
            }
        }
    }

    /// Whether the Dock icon shows the current playback progress bar.
    public var dockProgressVisible: Bool {
        get {
            access(keyPath: \.dockProgressVisible)
            if UserDefaults.standard.object(forKey: AppearanceKeys.dockProgressVisible) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: AppearanceKeys.dockProgressVisible)
        }
        set {
            withMutation(keyPath: \.dockProgressVisible) {
                UserDefaults.standard.set(newValue, forKey: AppearanceKeys.dockProgressVisible)
                NotificationCenter.default.post(
                    name: .dockProgressVisibilityChanged,
                    object: self
                )
            }
        }
    }

    // MARK: - Menu Bar Settings

    /// Whether the macOS menu bar item is enabled.
    public var menuBarEnabled: Bool {
        get {
            access(keyPath: \.menuBarEnabled)
            if UserDefaults.standard.object(forKey: MenuBarKeys.enabled) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: MenuBarKeys.enabled)
        }
        set {
            withMutation(keyPath: \.menuBarEnabled) {
                UserDefaults.standard.set(newValue, forKey: MenuBarKeys.enabled)
                if !newValue && !menuBarShowDockIcon {
                    UserDefaults.standard.set(true, forKey: MenuBarKeys.showDockIcon)
                    NotificationCenter.default.post(name: .dockIconVisibilityDidChange, object: self)
                }
                NotificationCenter.default.post(name: .menuBarSettingsDidChange, object: self)
            }
        }
    }

    /// Leading identifier shown in the macOS menu bar.
    ///
    /// Hiding the identifier while only the identifier is shown would leave nothing, so the
    /// latest choice wins and the other setting returns to its last usable value.
    public var menuBarIconStyle: MenuBarIconStyle {
        get {
            access(keyPath: \.menuBarIconStyle)
            guard let raw = UserDefaults.standard.string(forKey: MenuBarKeys.iconStyle),
                  let style = MenuBarIconStyle(rawValue: raw) else {
                return .wordmark
            }
            return style
        }
        set {
            if newValue == .hidden, menuBarDisplayMode == .iconOnly {
                let last = UserDefaults.standard.string(forKey: MenuBarKeys.lastTextDisplayMode)
                    .flatMap(MenuBarDisplayMode.init(rawValue:))
                withMutation(keyPath: \.menuBarDisplayMode) {
                    UserDefaults.standard.set((last ?? .lyrics).rawValue, forKey: MenuBarKeys.displayMode)
                }
            }
            withMutation(keyPath: \.menuBarIconStyle) {
                UserDefaults.standard.set(newValue.rawValue, forKey: MenuBarKeys.iconStyle)
                if newValue != .hidden {
                    UserDefaults.standard.set(newValue.rawValue, forKey: MenuBarKeys.lastVisibleIconStyle)
                }
                NotificationCenter.default.post(name: .menuBarSettingsDidChange, object: self)
            }
        }
    }

    /// Stroke or filled rendering style for the Nymphaea menu bar mark.
    public var menuBarNymphaeaStyle: MenuBarNymphaeaStyle {
        get {
            access(keyPath: \.menuBarNymphaeaStyle)
            guard let raw = UserDefaults.standard.string(forKey: MenuBarKeys.nymphaeaStyle),
                  let style = MenuBarNymphaeaStyle(rawValue: raw) else {
                return .line
            }
            return style
        }
        set {
            withMutation(keyPath: \.menuBarNymphaeaStyle) {
                UserDefaults.standard.set(newValue.rawValue, forKey: MenuBarKeys.nymphaeaStyle)
                NotificationCenter.default.post(name: .menuBarSettingsDidChange, object: self)
            }
        }
    }

    /// Monochrome or vermilion dual-tone color mode for the Nymphaea menu bar mark.
    public var menuBarNymphaeaColorMode: MenuBarNymphaeaColorMode {
        get {
            access(keyPath: \.menuBarNymphaeaColorMode)
            guard let raw = UserDefaults.standard.string(forKey: MenuBarKeys.nymphaeaColorMode),
                  let mode = MenuBarNymphaeaColorMode(rawValue: raw) else {
                return .dualTone
            }
            return mode
        }
        set {
            withMutation(keyPath: \.menuBarNymphaeaColorMode) {
                UserDefaults.standard.set(newValue.rawValue, forKey: MenuBarKeys.nymphaeaColorMode)
                NotificationCenter.default.post(name: .menuBarSettingsDidChange, object: self)
            }
        }
    }

    /// What the dot of the Nymphaea menu bar mark does while music plays.
    public var menuBarNymphaeaDotEffect: MenuBarNymphaeaDotEffect {
        get {
            access(keyPath: \.menuBarNymphaeaDotEffect)
            guard let raw = UserDefaults.standard.string(forKey: MenuBarKeys.nymphaeaDotEffect),
                  let effect = MenuBarNymphaeaDotEffect(rawValue: raw) else {
                return .breathing
            }
            return effect
        }
        set {
            withMutation(keyPath: \.menuBarNymphaeaDotEffect) {
                UserDefaults.standard.set(newValue.rawValue, forKey: MenuBarKeys.nymphaeaDotEffect)
                NotificationCenter.default.post(name: .menuBarSettingsDidChange, object: self)
            }
        }
    }

    /// Monochrome or vermilion dual-tone color mode for the Muci dot-matrix wordmark.
    public var menuBarWordmarkColorMode: MenuBarNymphaeaColorMode {
        get {
            access(keyPath: \.menuBarWordmarkColorMode)
            guard let raw = UserDefaults.standard.string(forKey: MenuBarKeys.wordmarkColorMode),
                  let mode = MenuBarNymphaeaColorMode(rawValue: raw) else {
                return .dualTone
            }
            return mode
        }
        set {
            withMutation(keyPath: \.menuBarWordmarkColorMode) {
                UserDefaults.standard.set(newValue.rawValue, forKey: MenuBarKeys.wordmarkColorMode)
                NotificationCenter.default.post(name: .menuBarSettingsDidChange, object: self)
            }
        }
    }

    /// Lights up the Muci wordmark dots sequentially in stroke order with real-time audio.
    public var menuBarWordmarkAudioReactiveEnabled: Bool {
        get {
            access(keyPath: \.menuBarWordmarkAudioReactiveEnabled)
            if UserDefaults.standard.object(forKey: MenuBarKeys.wordmarkAudioReactiveEnabled) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: MenuBarKeys.wordmarkAudioReactiveEnabled)
        }
        set {
            withMutation(keyPath: \.menuBarWordmarkAudioReactiveEnabled) {
                UserDefaults.standard.set(newValue, forKey: MenuBarKeys.wordmarkAudioReactiveEnabled)
                NotificationCenter.default.post(name: .menuBarSettingsDidChange, object: self)
            }
        }
    }

    /// Drives the 6-band menu bar spectrum with live audio when enabled, or renders a sculpted static silhouette.
    public var menuBarSpectrumAudioReactiveEnabled: Bool {
        get {
            access(keyPath: \.menuBarSpectrumAudioReactiveEnabled)
            if UserDefaults.standard.object(forKey: MenuBarKeys.spectrumAudioReactiveEnabled) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: MenuBarKeys.spectrumAudioReactiveEnabled)
        }
        set {
            withMutation(keyPath: \.menuBarSpectrumAudioReactiveEnabled) {
                UserDefaults.standard.set(newValue, forKey: MenuBarKeys.spectrumAudioReactiveEnabled)
                NotificationCenter.default.post(name: .menuBarSettingsDidChange, object: self)
            }
        }
    }

    /// Monochrome or pre-baked blurred album artwork mask coloring for the 6-band menu bar spectrum.
    public var menuBarSpectrumColorMode: MenuBarSpectrumColorMode {
        get {
            access(keyPath: \.menuBarSpectrumColorMode)
            guard let raw = UserDefaults.standard.string(forKey: MenuBarKeys.spectrumColorMode),
                  let mode = MenuBarSpectrumColorMode(rawValue: raw) else {
                return .monochrome
            }
            return mode
        }
        set {
            withMutation(keyPath: \.menuBarSpectrumColorMode) {
                UserDefaults.standard.set(newValue.rawValue, forKey: MenuBarKeys.spectrumColorMode)
                NotificationCenter.default.post(name: .menuBarSettingsDidChange, object: self)
            }
        }
    }

    /// Text mode shown alongside the menu bar identifier.
    public var menuBarDisplayMode: MenuBarDisplayMode {
        get {
            access(keyPath: \.menuBarDisplayMode)
            guard let raw = UserDefaults.standard.string(forKey: MenuBarKeys.displayMode),
                  let mode = MenuBarDisplayMode(rawValue: raw) else {
                return .lyrics
            }
            return mode
        }
        set {
            if newValue == .iconOnly, menuBarIconStyle == .hidden {
                let last = UserDefaults.standard.string(forKey: MenuBarKeys.lastVisibleIconStyle)
                    .flatMap(MenuBarIconStyle.init(rawValue:))
                withMutation(keyPath: \.menuBarIconStyle) {
                    UserDefaults.standard.set((last ?? .wordmark).rawValue, forKey: MenuBarKeys.iconStyle)
                }
            }
            withMutation(keyPath: \.menuBarDisplayMode) {
                UserDefaults.standard.set(newValue.rawValue, forKey: MenuBarKeys.displayMode)
                if newValue != .iconOnly {
                    UserDefaults.standard.set(newValue.rawValue, forKey: MenuBarKeys.lastTextDisplayMode)
                }
                NotificationCenter.default.post(name: .menuBarSettingsDidChange, object: self)
            }
        }
    }

    /// Maximum text width in points for song title or live lyrics in the menu bar.
    public var menuBarMaxTextWidth: Double {
        get {
            access(keyPath: \.menuBarMaxTextWidth)
            guard UserDefaults.standard.object(forKey: MenuBarKeys.maxTextWidth) != nil else {
                return Self.defaultMenuBarMaxTextWidth
            }
            let stored = UserDefaults.standard.double(forKey: MenuBarKeys.maxTextWidth)
            return min(max(stored, Self.menuBarMaxTextWidthRange.lowerBound), Self.menuBarMaxTextWidthRange.upperBound)
        }
        set {
            let clamped = min(max(newValue, Self.menuBarMaxTextWidthRange.lowerBound), Self.menuBarMaxTextWidthRange.upperBound)
            withMutation(keyPath: \.menuBarMaxTextWidth) {
                UserDefaults.standard.set(clamped, forKey: MenuBarKeys.maxTextWidth)
                NotificationCenter.default.post(name: .menuBarSettingsDidChange, object: self)
            }
        }
    }

    /// Whether the menu bar text slot keeps a constant width instead of fitting each line.
    public var menuBarFixedWidthEnabled: Bool {
        get {
            access(keyPath: \.menuBarFixedWidthEnabled)
            return UserDefaults.standard.bool(forKey: MenuBarKeys.fixedWidthEnabled)
        }
        set {
            withMutation(keyPath: \.menuBarFixedWidthEnabled) {
                UserDefaults.standard.set(newValue, forKey: MenuBarKeys.fixedWidthEnabled)
                NotificationCenter.default.post(name: .menuBarSettingsDidChange, object: self)
            }
        }
    }

    /// Whether the menu bar status item shows a persistent frosted capsule backdrop.
    public var menuBarCapsuleBackgroundEnabled: Bool {
        get {
            access(keyPath: \.menuBarCapsuleBackgroundEnabled)
            if UserDefaults.standard.object(forKey: MenuBarKeys.capsuleBackgroundEnabled) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: MenuBarKeys.capsuleBackgroundEnabled)
        }
        set {
            withMutation(keyPath: \.menuBarCapsuleBackgroundEnabled) {
                UserDefaults.standard.set(newValue, forKey: MenuBarKeys.capsuleBackgroundEnabled)
                NotificationCenter.default.post(name: .menuBarSettingsDidChange, object: self)
            }
        }
    }

    /// Whether icon-only mode briefly expands to show the new track title on track change.
    public var menuBarTrackChangeBannerEnabled: Bool {
        get {
            access(keyPath: \.menuBarTrackChangeBannerEnabled)
            if UserDefaults.standard.object(forKey: MenuBarKeys.trackChangeBannerEnabled) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: MenuBarKeys.trackChangeBannerEnabled)
        }
        set {
            withMutation(keyPath: \.menuBarTrackChangeBannerEnabled) {
                UserDefaults.standard.set(newValue, forKey: MenuBarKeys.trackChangeBannerEnabled)
                NotificationCenter.default.post(name: .menuBarSettingsDidChange, object: self)
            }
        }
    }

    /// Whether the Dock icon is shown while the menu bar item is active.
    public var menuBarShowDockIcon: Bool {
        get {
            access(keyPath: \.menuBarShowDockIcon)
            if UserDefaults.standard.object(forKey: MenuBarKeys.showDockIcon) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: MenuBarKeys.showDockIcon)
        }
        set {
            let effectiveValue = menuBarEnabled ? newValue : true
            withMutation(keyPath: \.menuBarShowDockIcon) {
                UserDefaults.standard.set(effectiveValue, forKey: MenuBarKeys.showDockIcon)
                NotificationCenter.default.post(name: .dockIconVisibilityDidChange, object: self)
                NotificationCenter.default.post(name: .menuBarSettingsDidChange, object: self)
            }
        }
    }

    /// Effective Dock visibility: disabling the menu bar always keeps the Dock icon visible.
    public var effectiveDockIconVisible: Bool {
        !menuBarEnabled || menuBarShowDockIcon
    }

    /// Whether app appearance follows system (true => preferredColorScheme(nil)).
    public var followSystemAppearance: Bool {
        get {
            access(keyPath: \.followSystemAppearance)
            if UserDefaults.standard.object(forKey: AppearanceKeys.followSystemAppearance) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: AppearanceKeys.followSystemAppearance)
        }
        set {
            withMutation(keyPath: \.followSystemAppearance) {
                UserDefaults.standard.set(
                    newValue,
                    forKey: AppearanceKeys.followSystemAppearance
                )
            }
            Task { @MainActor in
                self.applyAppearanceToAppAndWindows()
            }
        }
    }

    /// Manual appearance mode used only when followSystemAppearance == false.
    public var manualAppearance: ManualAppearance {
        get {
            access(keyPath: \.manualAppearance)
            let raw =
                UserDefaults.standard.string(forKey: AppearanceKeys.manualAppearance)
                ?? ManualAppearance.dark.rawValue
            return ManualAppearance(rawValue: raw) ?? .dark
        }
        set {
            withMutation(keyPath: \.manualAppearance) {
                UserDefaults.standard.set(
                    newValue.rawValue, forKey: AppearanceKeys.manualAppearance)
            }
            Task { @MainActor in
                self.applyAppearanceToAppAndWindows()
            }
        }
    }

    /// Backward-compatible appearance mode facade.
    public var appearanceMode: AppearanceMode {
        get {
            if followSystemAppearance { return .system }
            return manualAppearance == .dark ? .dark : .light
        }
        set {
            switch newValue {
            case .system:
                followSystemAppearance = true
            case .light:
                followSystemAppearance = false
                manualAppearance = .light
            case .dark:
                followSystemAppearance = false
                manualAppearance = .dark
            }
            UserDefaults.standard.set(newValue.rawValue, forKey: "appearance")
        }
    }

    /// Lyrics Background Mode
    public var lyricsBackgroundMode: LyricsBackgroundMode {
        get {
            access(keyPath: \.lyricsBackgroundMode)
            let raw =
                UserDefaults.standard.string(forKey: AppearanceKeys.lyricsBackgroundMode)
                ?? LyricsBackgroundMode.sidebar.rawValue
            return LyricsBackgroundMode(rawValue: raw) ?? .sidebar
        }
        set {
            withMutation(keyPath: \.lyricsBackgroundMode) {
                UserDefaults.standard.set(
                    newValue.rawValue, forKey: AppearanceKeys.lyricsBackgroundMode)
            }
        }
    }

    /// Home card material mode.
    public var homeCardMaterialMode: HomeCardMaterialMode {
        get {
            access(keyPath: \.homeCardMaterialMode)
            let raw =
                UserDefaults.standard.string(forKey: AppearanceKeys.homeCardMaterialMode)
                ?? HomeCardMaterialMode.frostedGlass.rawValue
            return HomeCardMaterialMode(rawValue: raw) ?? .frostedGlass
        }
        set {
            withMutation(keyPath: \.homeCardMaterialMode) {
                UserDefaults.standard.set(
                    newValue.rawValue, forKey: AppearanceKeys.homeCardMaterialMode)
            }
        }
    }

    /// Custom order for Home page content sections, stored as stable section ids.
    public var homeSectionOrder: [HomeSection] {
        get {
            access(keyPath: \.homeSectionOrder)
            let rawIDs = UserDefaults.standard.stringArray(forKey: AppearanceKeys.homeSectionOrder)
                ?? HomeSection.defaultOrder.map(\.rawValue)
            return HomeSection.normalizedOrder(from: rawIDs)
        }
        set {
            withMutation(keyPath: \.homeSectionOrder) {
                let normalizedIDs = HomeSection.normalizedOrder(from: newValue.map(\.rawValue))
                    .map(\.rawValue)
                UserDefaults.standard.set(normalizedIDs, forKey: AppearanceKeys.homeSectionOrder)
            }
        }
    }

    static let defaultHomeMottoText = "“Where words fail, music speaks.”"
    static let defaultHomeMottoTranslation = "言所不及处，笙箫相继。"
    static let defaultHomeMottoNote = "— Hans Christian Andersen"

    public var homeMottoText: String {
        get {
            access(keyPath: \.homeMottoText)
            return UserDefaults.standard.string(forKey: AppearanceKeys.homeMottoText) ?? Self.defaultHomeMottoText
        }
        set {
            withMutation(keyPath: \.homeMottoText) {
                UserDefaults.standard.set(newValue, forKey: AppearanceKeys.homeMottoText)
            }
        }
    }

    public var homeMottoTranslation: String {
        get {
            access(keyPath: \.homeMottoTranslation)
            return UserDefaults.standard.string(forKey: AppearanceKeys.homeMottoTranslation) ?? Self.defaultHomeMottoTranslation
        }
        set {
            withMutation(keyPath: \.homeMottoTranslation) {
                UserDefaults.standard.set(newValue, forKey: AppearanceKeys.homeMottoTranslation)
            }
        }
    }

    public var homeMottoNote: String {
        get {
            access(keyPath: \.homeMottoNote)
            return UserDefaults.standard.string(forKey: AppearanceKeys.homeMottoNote) ?? Self.defaultHomeMottoNote
        }
        set {
            withMutation(keyPath: \.homeMottoNote) {
                UserDefaults.standard.set(newValue, forKey: AppearanceKeys.homeMottoNote)
            }
        }
    }

    public func resetHomeMotto() {
        homeMottoText = Self.defaultHomeMottoText
        homeMottoTranslation = Self.defaultHomeMottoTranslation
        homeMottoNote = Self.defaultHomeMottoNote
    }

    /// Whether imported tracks should appear immediately and fetch lyrics/artwork afterward.
    public var deferImportEnrichment: Bool {
        get {
            access(keyPath: \.deferImportEnrichment)
            if UserDefaults.standard.object(forKey: ImportKeys.deferImportEnrichment) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: ImportKeys.deferImportEnrichment)
        }
        set {
            withMutation(keyPath: \.deferImportEnrichment) {
                UserDefaults.standard.set(newValue, forKey: ImportKeys.deferImportEnrichment)
            }
        }
    }

    /// Accent color hex string (default: soft warm amber, desaturated for light-mode readability)
    @ObservationIgnored
    @AppStorage("accentColorHex") var accentColorHex: String = "#E6C799"

    /// Liquid Glass intensity (0.0 to 1.0)
    @ObservationIgnored
    @AppStorage("liquidGlassIntensity") var liquidGlassIntensity: Double = 1.0

    // MARK: - Native lyrics settings

    // Keep the persisted AMLL-prefixed keys used by live settings. The old
    // amllConfigJSON blob and unsplit lyricsFontName are no longer live inputs;
    // leave their stored values and the existing typography migration intact.

    /// Lyrics font name (Chinese/CJK)
    @ObservationIgnored
    @AppStorage("lyricsFontNameZh") public var lyricsFontNameZh: String = LyricsFontDefaults.chinese

    /// Lyrics font name (Latin/English)
    @ObservationIgnored
    @AppStorage("lyricsFontNameEn") public var lyricsFontNameEn: String = LyricsFontDefaults.english

    /// Translation font name
    @ObservationIgnored
    @AppStorage("lyricsTranslationFontName") public var lyricsTranslationFontName: String = LyricsFontDefaults.translation

    /// Translation font size
    @ObservationIgnored
    @AppStorage("lyricsTranslationFontSize") public var lyricsTranslationFontSize: Double = 15.0

    /// Translation font weight in light mode (100~900)
    @ObservationIgnored
    @AppStorage("lyricsTranslationFontWeightLight") public var lyricsTranslationFontWeightLight: Int = 500

    /// Translation font weight in dark mode (100~900)
    @ObservationIgnored
    @AppStorage("lyricsTranslationFontWeightDark") public var lyricsTranslationFontWeightDark: Int = 100

    /// Lyrics font weight in light mode (100~900)
    @ObservationIgnored
    @AppStorage("lyricsFontWeightLight") public var lyricsFontWeightLight: Int = 600

    /// Lyrics font weight in dark mode (100~900)
    @ObservationIgnored
    @AppStorage("lyricsFontWeightDark") public var lyricsFontWeightDark: Int = 100

    /// Lyrics font size
    @ObservationIgnored
    @AppStorage("lyricsFontSize") public var lyricsFontSize: Double = 26.0

    /// Lead-in milliseconds for near-switch lyric line advance
    @ObservationIgnored
    @AppStorage("lyricsLeadInMs") public var lyricsLeadInMs: Double = 600

    /// If the next main line begins within this gap (ms) after current main line ends,
    /// the lyrics renderer will early-switch to the next line using `lyricsLeadInMs`.
    @ObservationIgnored
    @AppStorage("lyricsNearSwitchGapMs") public var lyricsNearSwitchGapMs: Double = 160

    /// Global lyrics advance amount in milliseconds (positive value means lyrics appear earlier).
    @ObservationIgnored
    @AppStorage("lyricsGlobalAdvanceMs") public var lyricsGlobalAdvanceMs: Double = 0

    /// Render quality for lyric surfaces and skin scenes: the share of display resolution their
    /// glyph masks and offscreen effect surfaces render at (`renderScale`).
    public enum LyricsRenderQuality: String, CaseIterable, Identifiable {
        case low
        case medium
        case high

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .low: return "低"
            case .medium: return "中"
            case .high: return "高"
            }
        }

        public var resolutionDescription: String {
            switch self {
            case .low: return "0.5x 分辨率"
            case .medium: return "0.75x 分辨率"
            case .high: return "1.0x 分辨率"
            }
        }

        public var renderScale: Double {
            switch self {
            case .low: return 0.5
            case .medium: return 0.75
            case .high: return 1.0
            }
        }

        var sliderValue: Double {
            switch self {
            case .low: return 0
            case .medium: return 1
            case .high: return 2
            }
        }

        init(sliderValue: Double) {
            let index = Int(sliderValue.rounded())
            switch index {
            case 0: self = .low
            case 2: self = .high
            default: self = .medium
            }
        }
    }

    private enum LyricsSettingKeys {
        static let lyricsRenderQuality = "amllLyricsRenderQuality"
        static let highResolutionLyricsEnabled = "amllHighResolutionLyricsEnabled"
        static let discreteWordHighlightEnabled = "amllDiscreteWordHighlightEnabled"
        static let springEnabled = "amllLyricsSpringEnabled"
        static let showTranslation = "lyricsShowTranslation"
        static let showRomanization = "lyricsShowRomanization"
        static let springDuration = "amllLyricsSpringDuration"
        static let springBounce = "amllLyricsSpringBounce"
        static let dynamicSpringDurationEnabled = "amllLyricsDynamicSpringDurationEnabled"
        // This migration is intentionally keyed separately from the earlier
        // NativeLyrics migration. Its only baseline is the public main-build
        // default, never a default introduced by a NativeLyrics build.
        static let springDefaultsMigration = "lyricSpringDefaultsMigrationV2"
    }

    public static let lyricSpringDurationRange: ClosedRange<Double> = 0.30...1.20
    public static let lyricSpringBounceRange: ClosedRange<Double> = -0.25...3.25
    public static let defaultLyricSpringDuration: Double = 0.50
    public static let defaultLyricSpringBounce: Double = 0.75
    public static let defaultLyricDynamicSpringDurationEnabled: Bool = true
    private static let publicReleaseLyricSpringDuration: Double = 0.4
    private static let publicReleaseLyricSpringBounce: Double = 0.75
    /// The settings UI shows two decimal places. Keep an old persisted slider
    /// sample that renders as the default from taking a different solver path
    /// than an explicitly selected default. This is display-value
    /// canonicalization, not migration from any NativeLyrics-era defaults.
    private static let lyricSpringDisplayDefaultTolerance = 0.005

    private static func clampLyricSpringDuration(_ value: Double) -> Double {
        guard value.isFinite else { return defaultLyricSpringDuration }
        let clamped = min(max(value, lyricSpringDurationRange.lowerBound), lyricSpringDurationRange.upperBound)
        return abs(clamped - defaultLyricSpringDuration) < lyricSpringDisplayDefaultTolerance
            ? defaultLyricSpringDuration
            : clamped
    }

    private static func clampLyricSpringBounce(_ value: Double) -> Double {
        guard value.isFinite else { return defaultLyricSpringBounce }
        let clamped = min(max(value, lyricSpringBounceRange.lowerBound), lyricSpringBounceRange.upperBound)
        return abs(clamped - defaultLyricSpringBounce) < lyricSpringDisplayDefaultTolerance
            ? defaultLyricSpringBounce
            : clamped
    }

    private func migratePublicReleaseLyricSpringDefaults() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: LyricsSettingKeys.springDefaultsMigration) else { return }
        if let duration = defaults.object(forKey: LyricsSettingKeys.springDuration) as? NSNumber,
           let bounce = defaults.object(forKey: LyricsSettingKeys.springBounce) as? NSNumber,
           abs(duration.doubleValue - Self.publicReleaseLyricSpringDuration) < 0.0001,
           abs(bounce.doubleValue - Self.publicReleaseLyricSpringBounce) < 0.0001 {
            defaults.set(Self.defaultLyricSpringDuration, forKey: LyricsSettingKeys.springDuration)
            defaults.set(Self.defaultLyricSpringBounce, forKey: LyricsSettingKeys.springBounce)
        }
        defaults.set(true, forKey: LyricsSettingKeys.springDefaultsMigration)
    }

    /// Shared render quality for user-facing native lyric surfaces and skin scenes.
    public var lyricsRenderQuality: LyricsRenderQuality {
        get {
            access(keyPath: \.lyricsRenderQuality)
            let defaults = UserDefaults.standard
            if let stored = defaults.string(forKey: LyricsSettingKeys.lyricsRenderQuality),
               let quality = LyricsRenderQuality(rawValue: stored)
            {
                return quality
            }

            if defaults.object(forKey: LyricsSettingKeys.highResolutionLyricsEnabled) != nil {
                let migratedQuality: LyricsRenderQuality =
                    defaults.bool(forKey: LyricsSettingKeys.highResolutionLyricsEnabled) ? .high : .medium
                defaults.set(migratedQuality.rawValue, forKey: LyricsSettingKeys.lyricsRenderQuality)
                return migratedQuality
            }

            return .medium
        }
        set {
            withMutation(keyPath: \.lyricsRenderQuality) {
                UserDefaults.standard.set(newValue.rawValue, forKey: LyricsSettingKeys.lyricsRenderQuality)
            }
        }
    }

    /// Shared backing scale for user-facing AMLL lyric surfaces.
    public var lyricsRenderQualityScale: Double {
        lyricsRenderQuality.renderScale
    }

    /// Whether word-by-word AMLL highlighting should jump by whole words instead of sweeping left-to-right.
    public var lyricsDiscreteWordHighlightEnabled: Bool {
        get {
            access(keyPath: \.lyricsDiscreteWordHighlightEnabled)
            return UserDefaults.standard.bool(forKey: LyricsSettingKeys.discreteWordHighlightEnabled)
        }
        set {
            withMutation(keyPath: \.lyricsDiscreteWordHighlightEnabled) {
                UserDefaults.standard.set(newValue, forKey: LyricsSettingKeys.discreteWordHighlightEnabled)
            }
        }
    }

    public var lyricsSpringEnabled: Bool {
        get {
            access(keyPath: \.lyricsSpringEnabled)
            let defaults = UserDefaults.standard
            guard defaults.object(forKey: LyricsSettingKeys.springEnabled) != nil else { return true }
            return defaults.bool(forKey: LyricsSettingKeys.springEnabled)
        }
        set {
            withMutation(keyPath: \.lyricsSpringEnabled) {
                UserDefaults.standard.set(newValue, forKey: LyricsSettingKeys.springEnabled)
            }
        }
    }

    /// Whether lyric surfaces show the translation line when the lyrics carry one.
    public var lyricsShowTranslation: Bool {
        get {
            access(keyPath: \.lyricsShowTranslation)
            let defaults = UserDefaults.standard
            guard defaults.object(forKey: LyricsSettingKeys.showTranslation) != nil else { return true }
            return defaults.bool(forKey: LyricsSettingKeys.showTranslation)
        }
        set {
            guard newValue != self.lyricsShowTranslation else { return }
            withMutation(keyPath: \.lyricsShowTranslation) {
                UserDefaults.standard.set(newValue, forKey: LyricsSettingKeys.showTranslation)
            }
            Self.surroundings.lyricLineVisibilityChanged()
        }
    }

    /// Whether lyric surfaces show the pronunciation (romanization) line when the lyrics carry one.
    public var lyricsShowRomanization: Bool {
        get {
            access(keyPath: \.lyricsShowRomanization)
            let defaults = UserDefaults.standard
            guard defaults.object(forKey: LyricsSettingKeys.showRomanization) != nil else { return true }
            return defaults.bool(forKey: LyricsSettingKeys.showRomanization)
        }
        set {
            guard newValue != self.lyricsShowRomanization else { return }
            withMutation(keyPath: \.lyricsShowRomanization) {
                UserDefaults.standard.set(newValue, forKey: LyricsSettingKeys.showRomanization)
            }
            Self.surroundings.lyricLineVisibilityChanged()
        }
    }

    public var lyricsSpringDuration: Double {
        get {
            access(keyPath: \.lyricsSpringDuration)
            let defaults = UserDefaults.standard
            guard defaults.object(forKey: LyricsSettingKeys.springDuration) != nil else {
                return Self.defaultLyricSpringDuration
            }
            return Self.clampLyricSpringDuration(defaults.double(forKey: LyricsSettingKeys.springDuration))
        }
        set {
            withMutation(keyPath: \.lyricsSpringDuration) {
                UserDefaults.standard.set(Self.clampLyricSpringDuration(newValue), forKey: LyricsSettingKeys.springDuration)
            }
        }
    }

    public var lyricsSpringBounce: Double {
        get {
            access(keyPath: \.lyricsSpringBounce)
            let defaults = UserDefaults.standard
            guard defaults.object(forKey: LyricsSettingKeys.springBounce) != nil else {
                return Self.defaultLyricSpringBounce
            }
            return Self.clampLyricSpringBounce(defaults.double(forKey: LyricsSettingKeys.springBounce))
        }
        set {
            withMutation(keyPath: \.lyricsSpringBounce) {
                UserDefaults.standard.set(Self.clampLyricSpringBounce(newValue), forKey: LyricsSettingKeys.springBounce)
            }
        }
    }

    public var lyricsDynamicSpringDurationEnabled: Bool {
        get {
            access(keyPath: \.lyricsDynamicSpringDurationEnabled)
            let defaults = UserDefaults.standard
            guard defaults.object(forKey: LyricsSettingKeys.dynamicSpringDurationEnabled) != nil else {
                return Self.defaultLyricDynamicSpringDurationEnabled
            }
            return defaults.bool(forKey: LyricsSettingKeys.dynamicSpringDurationEnabled)
        }
        set {
            withMutation(keyPath: \.lyricsDynamicSpringDurationEnabled) {
                UserDefaults.standard.set(newValue, forKey: LyricsSettingKeys.dynamicSpringDurationEnabled)
            }
        }
    }

    public var lyricSpringUserSettings: LyricSpringUserSettings {
        LyricSpringUserSettings(
            enabled: lyricsSpringEnabled,
            duration: lyricsSpringDuration,
            bounce: lyricsSpringBounce,
            dynamicDuration: lyricsDynamicSpringDurationEnabled
        )
    }

    /// Now Playing skin identifier
    @ObservationIgnored
    @AppStorage("nowPlayingSkin") var nowPlayingSkin: String = "kmgccc.cassette"

    /// Single source of truth for Now Playing skin.
    public var selectedNowPlayingSkinID: String {
        get {
            access(keyPath: \.selectedNowPlayingSkinID)
            return nowPlayingSkin
        }
        set {
            let previous = nowPlayingSkin
            withMutation(keyPath: \.selectedNowPlayingSkinID) {
                nowPlayingSkin = newValue
                applySkinEntryDefaults(previous: previous, new: newValue)
            }
            Self.surroundings.nowPlayingSkinChanged()
        }
    }

    /// Visualizer choices are retained per skin by AudioVisualizationPreferences;
    /// only the rotating-cover presentation mode still has an entry default.
    private func applySkinEntryDefaults(previous: String, new: String) {
        guard previous != new else { return }
        if let key = Self.surroundings.skinDefaults(new)?.entryBooleanKey {
            UserDefaults.standard.set(true, forKey: key)
        }
    }

    // MARK: - Playback Settings

    /// When enabled, renderer sample timestamps retain a fixed 180ms lead so the
    /// inherent latency of the LED / spectrum / lyrics visual pipeline lines up
    /// with what the user hears. Default ON — improve visual sync out-of-the-box.
    /// When OFF the application adds no output lead.
    @ObservationIgnored
    @AppStorage("audioLookaheadEnabled") public var audioLookaheadEnabled: Bool = true

    /// Optional Core Audio output route for the App-owned renderer.
    /// Nil follows the user's system default output device.
    @ObservationIgnored
    @AppStorage("audioOutputDeviceUID") public var audioOutputDeviceUID: String?

    /// Legacy lookahead delay preference. The renderer timeline uses a
    /// fixed 180ms target; this stored value is preserved for compatibility and
    /// future UI work.
    @ObservationIgnored
    @AppStorage("lookaheadMs") var lookaheadMs: Double = 180

    /// Debug-only: when true, disables the application-owned renderer lead
    /// regardless of `audioLookaheadEnabled`. Not surfaced in any formal UI;
    /// used to isolate lookahead-related playback behavior. The persisted key
    /// retains its old name for compatibility.
    /// Default false — normal behavior is unchanged.
    @ObservationIgnored
    @AppStorage("audioDebugBypassDelayNode") public internal(set) var audioDebugBypassDelayNode: Bool = false

    /// Kill-switch for gapless scheduling (appending the next renderer segment
    /// on the same continuous timeline). Default ON. Turn OFF to load the next
    /// track only after completion without a
    /// rebuild — useful to isolate any gapless-related issue in the field.
    @ObservationIgnored
    @AppStorage("audioGaplessSchedulingEnabled") public var audioGaplessSchedulingEnabled: Bool = true

    /// Kill-switch for AAC gapless trimming (skipping encoder priming/padding at a
    /// gapless join so AAC→AAC boundaries don't insert the encoder's leading/
    /// trailing silence). Default ON. Turn OFF to keep Phase-1 gapless scheduling
    /// but schedule each next AAC item at full length — useful to isolate any
    /// trim-related issue without disabling gapless entirely. Only ever affects
    /// the gapless-append path for AAC files with reliable packet-table metadata;
    /// WAV / FLAC / MP3 and single-track playback are never trimmed.
    @ObservationIgnored
    @AppStorage("audioAACGaplessTrimEnabled") public var audioAACGaplessTrimEnabled: Bool = true

    // MARK: - Now Playing Background Settings

    /// Enable BKArt animated background layer in Now Playing.
    @ObservationIgnored
    @AppStorage("nowPlayingArtBackgroundEnabled") public var nowPlayingArtBackgroundEnabled: Bool = true

    /// Enable BKArt animated background layer in the fullscreen player.
    @ObservationIgnored
    @AppStorage("fullscreenArtBackgroundEnabled") public internal(set) var fullscreenArtBackgroundEnabled: Bool = true

    /// Legacy background blur multiplier (kept for compatibility)
    @ObservationIgnored
    @AppStorage("nowPlayingBackgroundBlur") var nowPlayingBackgroundBlur: Double = 1.0

    /// Legacy background brightness offset (kept for compatibility)
    @ObservationIgnored
    @AppStorage("nowPlayingBackgroundBrightness") var nowPlayingBackgroundBrightness: Double = 0.0

    /// Legacy background saturation multiplier (kept for compatibility)
    @ObservationIgnored
    @AppStorage("nowPlayingBackgroundSaturation") var nowPlayingBackgroundSaturation: Double = 1.0

    /// Mesh motion amplitude
    @ObservationIgnored
    @AppStorage("nowPlayingMeshAmplitude") var nowPlayingMeshAmplitude: Double = 2.0

    /// Mesh flow speed
    @ObservationIgnored
    @AppStorage("nowPlayingMeshFlowSpeed") var nowPlayingMeshFlowSpeed: Double = 0.6

    /// Edge definition for mesh boundaries (soft -> sharp)
    @ObservationIgnored
    @AppStorage("nowPlayingMeshSharpness") var nowPlayingMeshSharpness: Double = 0.4

    /// Soft blur amount for mesh color transitions
    @ObservationIgnored
    @AppStorage("nowPlayingMeshSoftness") var nowPlayingMeshSoftness: Double = 1.0

    /// Saturation boost for artwork-derived mesh colors
    @ObservationIgnored
    @AppStorage("nowPlayingMeshColorBoost") var nowPlayingMeshColorBoost: Double = 1.8

    /// Contrast tuning for mesh regions
    @ObservationIgnored
    @AppStorage("nowPlayingMeshContrast") var nowPlayingMeshContrast: Double = 1.38

    /// Low-frequency impact multiplier for background pulse
    @ObservationIgnored
    @AppStorage("nowPlayingMeshBassImpact") var nowPlayingMeshBassImpact: Double = 0.7

    // MARK: - Now Playing Background Dynamics

    /// Optional transient brightness overlay mix (0...0.80).
    @ObservationIgnored
    @AppStorage("bgKickToBrightnessMix") var bgKickToBrightnessMix: Double = 0.79

    /// Kick-driven mesh displacement amount (0...1).
    @ObservationIgnored
    @AppStorage("bgKickDisplaceAmount") var bgKickDisplaceAmount: Double = 0.84

    /// Kick-driven mesh scale amount (0...0.03).
    @ObservationIgnored
    @AppStorage("bgKickScaleAmount") var bgKickScaleAmount: Double = 0.03

    /// Quiet-track suppression mode: "off" | "mild" | "strong".
    @ObservationIgnored
    @AppStorage("bgQuietSuppressionMode") var bgQuietSuppressionMode: String = "mild"

    /// Shuffle enabled
    public var shuffleEnabled: Bool {
        get {
            access(keyPath: \.shuffleEnabled)
            return readLegacyPlaybackFields().shuffleEnabled
        }
        set {
            withMutation(keyPath: \.shuffleEnabled) {
                var fields = readLegacyPlaybackFields()
                fields.shuffleEnabled = newValue
                writePlaybackOrder(derivePlaybackOrderMode(from: fields))
            }
        }
    }

    /// Repeat mode: "off", "all", "one"
    var repeatMode: String {
        get {
            access(keyPath: \.repeatMode)
            return readLegacyPlaybackFields().repeatMode
        }
        set {
            withMutation(keyPath: \.repeatMode) {
                var fields = readLegacyPlaybackFields()
                fields.repeatMode = newValue
                writePlaybackOrder(derivePlaybackOrderMode(from: fields))
            }
        }
    }

    /// Pause playback after current song finishes (single-cycle stop mode).
    var stopAfterTrack: Bool {
        get {
            access(keyPath: \.stopAfterTrack)
            return readLegacyPlaybackFields().stopAfterTrack
        }
        set {
            withMutation(keyPath: \.stopAfterTrack) {
                var fields = readLegacyPlaybackFields()
                fields.stopAfterTrack = newValue
                writePlaybackOrder(derivePlaybackOrderMode(from: fields))
            }
        }
    }

    public var playbackOrderMode: PlaybackOrderMode {
        get {
            access(keyPath: \.playbackOrderMode)

            if let rawValue = UserDefaults.standard.string(forKey: PlaybackOrderKeys.mode),
                let mode = PlaybackOrderMode(rawValue: rawValue)
            {
                return mode
            }

            let fields = readLegacyPlaybackFields()
            guard fields.hasStoredValue else { return .sequence }
            return derivePlaybackOrderMode(from: fields)
        }
        set {
            setPlaybackOrderMode(newValue)
        }
    }

    public func setPlaybackOrderMode(_ mode: PlaybackOrderMode, announceChange: Bool = false) {
        let oldMode = playbackOrderMode

        withMutation(keyPath: \.playbackOrderMode) {
            writePlaybackOrder(mode)
        }

        guard announceChange, oldMode != mode else { return }
        NotificationCenter.default.post(name: .playbackModeChanged, object: nil)
    }

    private struct LegacyPlaybackOrderFields {
        var shuffleEnabled: Bool
        var repeatMode: String
        var stopAfterTrack: Bool
        var hasStoredValue: Bool
    }

    private func readLegacyPlaybackFields() -> LegacyPlaybackOrderFields {
        let defaults = UserDefaults.standard
        let hasShuffle = defaults.object(forKey: PlaybackOrderKeys.shuffleEnabled) != nil
        let hasRepeat = defaults.object(forKey: PlaybackOrderKeys.repeatMode) != nil
        let hasStopAfterTrack = defaults.object(forKey: PlaybackOrderKeys.stopAfterTrack) != nil

        return LegacyPlaybackOrderFields(
            shuffleEnabled: hasShuffle ? defaults.bool(forKey: PlaybackOrderKeys.shuffleEnabled) : false,
            repeatMode: defaults.string(forKey: PlaybackOrderKeys.repeatMode) ?? "off",
            stopAfterTrack: hasStopAfterTrack ? defaults.bool(forKey: PlaybackOrderKeys.stopAfterTrack) : false,
            hasStoredValue: hasShuffle || hasRepeat || hasStopAfterTrack
        )
    }

    private func derivePlaybackOrderMode(from fields: LegacyPlaybackOrderFields) -> PlaybackOrderMode {
        if fields.stopAfterTrack { return .stopAfterTrack }
        if fields.repeatMode == "one" { return .repeatOne }
        if fields.shuffleEnabled { return .shuffle }
        return .sequence
    }

    private func writePlaybackOrder(_ mode: PlaybackOrderMode) {
        let defaults = UserDefaults.standard
        defaults.set(mode.rawValue, forKey: PlaybackOrderKeys.mode)

        switch mode {
        case .sequence:
            defaults.set(false, forKey: PlaybackOrderKeys.shuffleEnabled)
            defaults.set("off", forKey: PlaybackOrderKeys.repeatMode)
            defaults.set(false, forKey: PlaybackOrderKeys.stopAfterTrack)
        case .shuffle:
            defaults.set(true, forKey: PlaybackOrderKeys.shuffleEnabled)
            defaults.set("off", forKey: PlaybackOrderKeys.repeatMode)
            defaults.set(false, forKey: PlaybackOrderKeys.stopAfterTrack)
        case .repeatOne:
            defaults.set(false, forKey: PlaybackOrderKeys.shuffleEnabled)
            defaults.set("one", forKey: PlaybackOrderKeys.repeatMode)
            defaults.set(false, forKey: PlaybackOrderKeys.stopAfterTrack)
        case .stopAfterTrack:
            defaults.set(false, forKey: PlaybackOrderKeys.shuffleEnabled)
            defaults.set("off", forKey: PlaybackOrderKeys.repeatMode)
            defaults.set(true, forKey: PlaybackOrderKeys.stopAfterTrack)
        }
    }

    // MARK: - External Playback Settings

    private enum ExternalPlaybackKeys {
        static let sourcePreferences = "externalPlaybackSourcePreferences"
        static let appleMusicLyricsAdjustment = "appleMusicLyricsAdjustment"
        static let systemNowPlayingLyricsAdjustment = "systemNowPlayingLyricsAdjustment"
    }

    public static let externalLyricsAdjustmentRange: ClosedRange<Double> = -60...60

    public var appleMusicLyricsAdjustment = UserDefaults.standard.double(
        forKey: ExternalPlaybackKeys.appleMusicLyricsAdjustment
    ) {
        didSet {
            UserDefaults.standard.set(appleMusicLyricsAdjustment, forKey: ExternalPlaybackKeys.appleMusicLyricsAdjustment)
        }
    }

    public var systemNowPlayingLyricsAdjustment = UserDefaults.standard.double(
        forKey: ExternalPlaybackKeys.systemNowPlayingLyricsAdjustment
    ) {
        didSet {
            UserDefaults.standard.set(systemNowPlayingLyricsAdjustment, forKey: ExternalPlaybackKeys.systemNowPlayingLyricsAdjustment)
        }
    }

    public func externalLyricsDelay(for source: PlaybackSource) -> Double {
        // Built-in calibration is relative to the provider's published playback time.
        switch source {
        case .local:
            return 0
        case .appleMusic:
            return 0.15 + clampedExternalLyricsAdjustment(appleMusicLyricsAdjustment)
        case .systemNowPlaying:
            return -0.65 + clampedExternalLyricsAdjustment(systemNowPlayingLyricsAdjustment)
        }
    }

    private func clampedExternalLyricsAdjustment(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        let range = Self.externalLyricsAdjustmentRange
        return min(max(value, range.lowerBound), range.upperBound)
    }

    /// Whether to show the playback source switcher (local / Apple Music) in the sidebar.
    /// When false, shows the legacy app header (icon + app name) instead.
    @ObservationIgnored
    @AppStorage("showPlaybackSourceSwitcher") public var showPlaybackSourceSwitcher: Bool = true

    /// Whether the "System Now Playing" (其他) playback mode is available.
    /// When enabled, the sidebar shows three modes: Local / Apple Music / Other.
    /// When disabled, only Local and Apple Music are shown.
    /// This is an opt-in because System Now Playing relies on macOS MediaRemote,
    /// which may be unstable (spotty metadata, no reliable progress control,
    /// and limited pause/resume support). Users who only need local library
    /// or Apple Music can safely disable it to declutter the UI.
    @ObservationIgnored
    @AppStorage("enableSystemNowPlayingMode") public var enableSystemNowPlayingMode: Bool = false

    /// Whether real-time Core Audio Process Tap capture is enabled for external playback visualization.
    /// Defaults to false so system audio recording permission is requested only on explicit user action.
    @ObservationIgnored
    @AppStorage("externalAudioCaptureEnabled") public var externalAudioCaptureEnabled: Bool = false

    public var externalPlaybackSourcePreferences: [ExternalPlaybackSourcePreference] {
        get {
            access(keyPath: \.externalPlaybackSourcePreferences)
            guard let data = UserDefaults.standard.data(forKey: ExternalPlaybackKeys.sourcePreferences),
                  let decoded = try? JSONDecoder().decode([ExternalPlaybackSourcePreference].self, from: data)
            else {
                return []
            }
            return Self.normalizedExternalPlaybackSourcePreferences(decoded)
        }
        set {
            withMutation(keyPath: \.externalPlaybackSourcePreferences) {
                let normalized = Self.normalizedExternalPlaybackSourcePreferences(newValue)
                if let data = try? JSONEncoder().encode(normalized) {
                    UserDefaults.standard.set(data, forKey: ExternalPlaybackKeys.sourcePreferences)
                }
                NotificationCenter.default.post(
                    name: .externalPlaybackSourcePreferencesDidChange,
                    object: self
                )
            }
        }
    }

    private static func normalizedExternalPlaybackSourcePreferences(
        _ preferences: [ExternalPlaybackSourcePreference]
    ) -> [ExternalPlaybackSourcePreference] {
        var seen = Set<String>()
        var hasPinned = false
        var normalized: [ExternalPlaybackSourcePreference] = []
        normalized.reserveCapacity(preferences.count)
        for preference in preferences {
            let id = preference.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !id.isEmpty, seen.insert(id).inserted else { continue }
            let bundleIdentifier = preference.bundleIdentifier
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let displayName = preference.displayName
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let isPinned = !preference.isDisabled && preference.isPinned && !hasPinned
            if isPinned {
                hasPinned = true
            }
            normalized.append(
                ExternalPlaybackSourcePreference(
                    id: id,
                    bundleIdentifier: bundleIdentifier.isEmpty ? id : bundleIdentifier,
                    displayName: displayName.isEmpty ? id : displayName,
                    isDisabled: preference.isDisabled,
                    isPinned: isPinned
                )
            )
        }
        return normalized
    }

    // MARK: - Fullscreen Player Settings

    private enum FullscreenLyricsKeys {
        static let fontDefaultsMigration = "lyricsTypographyDefaultsMigrated_v2"
        static let perSkinTypographyDefaultsMigration = "fullscreenLyricsPerSkinTypographyDefaults_v7"
        static let perSkinTypographyEnabled = "fullscreenLyricsPerSkinTypographyEnabled"
        static let perSkinTypographyProfiles = "fullscreenLyricsPerSkinTypographyProfiles_v1"
        static let fontNameZh = "fullscreenLyricsFontNameZh"
        static let fontNameEn = "fullscreenLyricsFontNameEn"
        static let translationFontName = "fullscreenLyricsTranslationFontName"
        static let fontWeight = "fullscreenLyricsFontWeight"
        static let translationFontWeight = "fullscreenLyricsTranslationFontWeight"
        static let fontSize = "fullscreenLyricsFontSize"
        static let translationFontSize = "fullscreenLyricsTranslationFontSize"
    }

    public enum FullscreenDefaults {
        static let artworkScale: Double = 1.1
        static let lyricsFontScale: Double = 2.0
        public static let dimmingIntensity: Double = 0.15
        static let miniplayerHeight: Double = 60

        static let lyricsFontNameZh = FullscreenLyricsTypography.defaultValue.mainFontNameZh
        static let lyricsFontNameEn = FullscreenLyricsTypography.defaultValue.mainFontNameEn
        static let lyricsTranslationFontName = FullscreenLyricsTypography.defaultValue.translationFontName
        static let lyricsFontWeight = FullscreenLyricsTypography.defaultValue.mainFontWeight
        static let lyricsTranslationFontWeight = FullscreenLyricsTypography.defaultValue.translationFontWeight
        static let lyricsFontSize: Double = FullscreenLyricsTypography.defaultValue.mainFontSize
        static let lyricsTranslationFontSize: Double = FullscreenLyricsTypography.defaultValue.translationFontSize
    }

    /// The initial fullscreen background dimming varies by skin. The stored
    /// preference remains shared for backward compatibility; this only changes
    /// the value used before the user has made an explicit choice.
    public static func defaultFullscreenDimmingIntensity(for skinID: String) -> Double {
        surroundings.skinDefaults(skinID)?.dimming
            ?? FullscreenDefaults.dimmingIntensity
    }

    /// Observation-only revision used by fullscreen surfaces to reapply AMLL
    /// when a per-skin profile changes without changing the global keys.
    public internal(set) var fullscreenLyricsTypographyRevision: UInt64 = 0

    /// Whether fullscreen lyrics typography is stored independently per skin.
    /// The global fullscreen typography is retained while this is enabled, so
    /// turning the switch off and on never loses either configuration set.
    public var fullscreenLyricsUsesPerSkinTypography: Bool {
        get {
            access(keyPath: \.fullscreenLyricsUsesPerSkinTypography)
            let defaults = UserDefaults.standard
            guard defaults.object(forKey: FullscreenLyricsKeys.perSkinTypographyEnabled) != nil else {
                return true
            }
            return defaults.bool(forKey: FullscreenLyricsKeys.perSkinTypographyEnabled)
        }
        set {
            guard newValue != fullscreenLyricsUsesPerSkinTypography else { return }
            if newValue {
                snapshotMissingFullscreenLyricsTypographyProfiles()
            }
            withMutation(keyPath: \.fullscreenLyricsUsesPerSkinTypography) {
                UserDefaults.standard.set(
                    newValue,
                    forKey: FullscreenLyricsKeys.perSkinTypographyEnabled
                )
            }
            markFullscreenLyricsTypographyDidChange()
        }
    }

    public enum FullscreenMiniPlayerGlassMaterial: String, CaseIterable, Identifiable {
        case clear
        case normal

        public var id: String { rawValue }
    }

    /// Fullscreen player artwork scale (default varies by skin, stored per skin ID)
    public var fullscreenArtworkScale: Double {
        get {
            access(keyPath: \.fullscreenArtworkScale)
            _ = Self.surroundings.fullscreenSkinID()
            return artworkScale(for: Self.surroundings.fullscreenSkinID())
        }
        set {
            withMutation(keyPath: \.fullscreenArtworkScale) {
                setArtworkScale(newValue, for: Self.surroundings.fullscreenSkinID())
            }
        }
    }

    public static func defaultArtworkScale(for skinID: String) -> Double {
        surroundings.skinDefaults(skinID)?.artworkScale ?? 1.1
    }

    public static func maxArtworkScale(for skinID: String) -> Double {
        surroundings.skinDefaults(skinID)?.maximumArtworkScale ?? 1.6
    }

    public func artworkScale(for skinID: String) -> Double {
        let key = "fullscreenArtworkScale_" + skinID.replacingOccurrences(of: ".", with: "_")
        let defaultVal = Self.defaultArtworkScale(for: skinID)
        let scale = UserDefaults.standard.object(forKey: key) as? Double ?? defaultVal
        let maxVal = Self.maxArtworkScale(for: skinID)
        return min(max(scale, 0.9), maxVal)
    }

    public func setArtworkScale(_ scale: Double, for skinID: String) {
        let key = "fullscreenArtworkScale_" + skinID.replacingOccurrences(of: ".", with: "_")
        let maxVal = Self.maxArtworkScale(for: skinID)
        let clamped = min(max(scale, 0.9), maxVal)
        UserDefaults.standard.set(clamped, forKey: key)
    }

    /// Fullscreen player lyrics font size multiplier (1.0 to 3.0, default 2.0)
    @ObservationIgnored
    @AppStorage("fullscreenLyricsFontScale") var fullscreenLyricsFontScale: Double =
        FullscreenDefaults.lyricsFontScale

    /// Fullscreen player background dimming intensity (0.0 to 0.5, default 0.15)
    @ObservationIgnored
    @AppStorage("fullscreenDimmingIntensity") public internal(set) var fullscreenDimmingIntensity: Double =
        FullscreenDefaults.dimmingIntensity

    /// Fullscreen player miniplayer bar height (40 to 80, default 60)
    @ObservationIgnored
    @AppStorage("fullscreenMiniplayerHeight") var fullscreenMiniplayerHeight: Double =
        FullscreenDefaults.miniplayerHeight

    @ObservationIgnored
    @AppStorage("fullscreenMiniPlayerGlassMaterial") private var fullscreenMiniPlayerGlassMaterialRaw: String =
        FullscreenMiniPlayerGlassMaterial.clear.rawValue

    public var fullscreenMiniPlayerGlassMaterial: FullscreenMiniPlayerGlassMaterial {
        get {
            access(keyPath: \.fullscreenMiniPlayerGlassMaterial)
            if fullscreenMiniPlayerGlassMaterialRaw == "darkGlass" {
                return .normal
            }
            return FullscreenMiniPlayerGlassMaterial(rawValue: fullscreenMiniPlayerGlassMaterialRaw) ?? .clear
        }
        set {
            withMutation(keyPath: \.fullscreenMiniPlayerGlassMaterial) {
                fullscreenMiniPlayerGlassMaterialRaw = newValue.rawValue
            }
        }
    }

    /// The shared fullscreen typography edited when per-skin mode is off.
    var globalFullscreenLyricsTypography: FullscreenLyricsTypography {
        access(keyPath: \.globalFullscreenLyricsTypography)
        return FullscreenLyricsTypography(
            mainFontNameZh: fullscreenLyricsFontNameZh,
            mainFontNameEn: fullscreenLyricsFontNameEn,
            translationFontName: fullscreenLyricsTranslationFontName,
            mainFontWeight: fullscreenLyricsFontWeight,
            translationFontWeight: fullscreenLyricsTranslationFontWeight,
            mainFontSize: fullscreenLyricsFontSize,
            translationFontSize: fullscreenLyricsTranslationFontSize
        )
    }

    /// Typography saved for one fullscreen skin. Every known fullscreen skin
    /// gets its own profile; an unknown skin can still inherit the global
    /// typography until it is first edited.
    func fullscreenLyricsTypography(for skinID: String) -> FullscreenLyricsTypography {
        let normalizedSkinID = skinID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedSkinID.isEmpty,
              let stored = loadFullscreenLyricsTypographyProfiles()[normalizedSkinID]
        else {
            return globalFullscreenLyricsTypography
        }
        return stored
    }

    /// Typography currently consumed by the fullscreen AMLL surface.
    public var effectiveFullscreenLyricsTypography: FullscreenLyricsTypography {
        access(keyPath: \.effectiveFullscreenLyricsTypography)
        if fullscreenLyricsUsesPerSkinTypography {
            return fullscreenLyricsTypography(for: Self.surroundings.fullscreenSkinID())
        }
        return globalFullscreenLyricsTypography
    }

    /// Persist one fullscreen skin's typography without touching the global
    /// values or any other skin profile.
    public func setFullscreenLyricsTypography(
        _ typography: FullscreenLyricsTypography,
        for skinID: String
    ) {
        let normalizedSkinID = skinID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedSkinID.isEmpty else { return }

        var profiles = loadFullscreenLyricsTypographyProfiles()
        guard profiles[normalizedSkinID] != typography else { return }
        profiles[normalizedSkinID] = typography
        saveFullscreenLyricsTypographyProfiles(profiles)
        markFullscreenLyricsTypographyDidChange()
    }

    /// The last decoded profiles and the stored bytes they came from. Views read
    /// the effective typography on every update; the JSON is decoded only when
    /// the stored value changes.
    @ObservationIgnored
    private var typographyProfilesCache: (data: Data, profiles: [String: FullscreenLyricsTypography])?

    private func loadFullscreenLyricsTypographyProfiles()
        -> [String: FullscreenLyricsTypography]
    {
        guard let data = UserDefaults.standard.data(
            forKey: FullscreenLyricsKeys.perSkinTypographyProfiles
        ) else {
            return [:]
        }
        if let cached = typographyProfilesCache, cached.data == data {
            return cached.profiles
        }
        let profiles = decodeFullscreenLyricsTypographyProfiles(data)
        if let stored = UserDefaults.standard.data(forKey: FullscreenLyricsKeys.perSkinTypographyProfiles) {
            typographyProfilesCache = (stored, profiles)
        }
        return profiles
    }

    private func decodeFullscreenLyricsTypographyProfiles(_ data: Data)
        -> [String: FullscreenLyricsTypography]
    {
        var decoded = (try? JSONDecoder().decode(
            [String: FullscreenLyricsTypography].self,
            from: data
        )) ?? [:]

        var migrated = false
        for (skinID, var profile) in decoded {
            var profileChanged = false
            if profile.mainFontNameZh == LyricsFontDefaults.legacySystemDefault {
                profile.mainFontNameZh = LyricsFontDefaults.chinese
                profileChanged = true
            }
            if profile.mainFontNameEn == LyricsFontDefaults.legacySystemDefault {
                profile.mainFontNameEn = LyricsFontDefaults.english
                profileChanged = true
            }
            if profile.translationFontName == LyricsFontDefaults.legacySystemDefault {
                profile.translationFontName = LyricsFontDefaults.translation
                profileChanged = true
            }
            if profile.mainFontSize == 50.0 {
                profile.mainFontSize = 53.0
                profileChanged = true
            }
            if profileChanged {
                decoded[skinID] = profile
                migrated = true
            }
        }

        if migrated {
            if let encoded = try? JSONEncoder().encode(decoded) {
                UserDefaults.standard.set(encoded, forKey: FullscreenLyricsKeys.perSkinTypographyProfiles)
            }
        }
        
        return decoded
    }

    private func saveFullscreenLyricsTypographyProfiles(
        _ profiles: [String: FullscreenLyricsTypography]
    ) {
        guard let data = try? JSONEncoder().encode(profiles) else { return }
        UserDefaults.standard.set(data, forKey: FullscreenLyricsKeys.perSkinTypographyProfiles)
    }

    private func seedDefaultFullscreenLyricsTypographyProfilesIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: FullscreenLyricsKeys.perSkinTypographyDefaultsMigration) else {
            return
        }

        var profiles = loadFullscreenLyricsTypographyProfiles()
        let globalTypography = FullscreenLyricsTypography(
            mainFontNameZh: defaults.string(forKey: FullscreenLyricsKeys.fontNameZh)
                ?? FullscreenDefaults.lyricsFontNameZh,
            mainFontNameEn: defaults.string(forKey: FullscreenLyricsKeys.fontNameEn)
                ?? FullscreenDefaults.lyricsFontNameEn,
            translationFontName: defaults.string(forKey: FullscreenLyricsKeys.translationFontName)
                ?? FullscreenDefaults.lyricsTranslationFontName,
            mainFontWeight: (defaults.object(forKey: FullscreenLyricsKeys.fontWeight) as? NSNumber)?
                .intValue ?? FullscreenDefaults.lyricsFontWeight,
            translationFontWeight: (defaults.object(
                forKey: FullscreenLyricsKeys.translationFontWeight
            ) as? NSNumber)?.intValue ?? FullscreenDefaults.lyricsTranslationFontWeight,
            mainFontSize: (defaults.object(forKey: FullscreenLyricsKeys.fontSize) as? NSNumber)?
                .doubleValue ?? FullscreenDefaults.lyricsFontSize,
            translationFontSize: (defaults.object(
                forKey: FullscreenLyricsKeys.translationFontSize
            ) as? NSNumber)?.doubleValue ?? FullscreenDefaults.lyricsTranslationFontSize
        )
        let shouldUseSkinDefaults = globalTypography == FullscreenLyricsTypography.defaultValue

        var didChange = false
        for skinID in Self.surroundings.fullscreenSkinIDs() {
            let skinDefault = FullscreenLyricsTypography.defaultValue(
                forFullscreenSkinID: skinID
            )
            if let existing = profiles[skinID] {
                let isPreviousGeneratedDefault = FullscreenLyricsTypography
                    .previousDefaultValues(forFullscreenSkinID: skinID)
                    .contains(existing)
                let isGeneratedDefault = existing == globalTypography
                    || existing == FullscreenLyricsTypography.defaultValue
                    || isPreviousGeneratedDefault
                guard isGeneratedDefault else { continue }

                let target = isPreviousGeneratedDefault || shouldUseSkinDefaults
                    ? skinDefault
                    : globalTypography
                if existing != target {
                    profiles[skinID] = target
                    didChange = true
                }
            } else {
                profiles[skinID] = shouldUseSkinDefaults ? skinDefault : globalTypography
                didChange = true
            }
        }

        if didChange {
            saveFullscreenLyricsTypographyProfiles(profiles)
        }
        defaults.set(true, forKey: FullscreenLyricsKeys.perSkinTypographyDefaultsMigration)
    }

    private func snapshotMissingFullscreenLyricsTypographyProfiles() {
        var profiles = loadFullscreenLyricsTypographyProfiles()
        let globalTypography = globalFullscreenLyricsTypography
        let shouldUseSkinDefaults = globalTypography == FullscreenLyricsTypography.defaultValue
        var didChange = false

        for skinID in Self.surroundings.fullscreenSkinIDs() {
            guard profiles[skinID] == nil else { continue }
            profiles[skinID] = shouldUseSkinDefaults
                ? FullscreenLyricsTypography.defaultValue(forFullscreenSkinID: skinID)
                : globalTypography
            didChange = true
        }

        if didChange {
            saveFullscreenLyricsTypographyProfiles(profiles)
        }
    }

    private func markFullscreenLyricsTypographyDidChange() {
        withMutation(keyPath: \.fullscreenLyricsTypographyRevision) {
            fullscreenLyricsTypographyRevision &+= 1
        }
    }

    /// Fullscreen lyrics font name (Chinese/CJK).
    public var fullscreenLyricsFontNameZh: String {
        get {
            access(keyPath: \.fullscreenLyricsFontNameZh)
            return UserDefaults.standard.string(forKey: FullscreenLyricsKeys.fontNameZh)
                ?? FullscreenDefaults.lyricsFontNameZh
        }
        set {
            withMutation(keyPath: \.fullscreenLyricsFontNameZh) {
                UserDefaults.standard.set(newValue, forKey: FullscreenLyricsKeys.fontNameZh)
            }
            markFullscreenLyricsTypographyDidChange()
        }
    }

    /// Fullscreen lyrics font name (Latin/English).
    public var fullscreenLyricsFontNameEn: String {
        get {
            access(keyPath: \.fullscreenLyricsFontNameEn)
            return UserDefaults.standard.string(forKey: FullscreenLyricsKeys.fontNameEn)
                ?? FullscreenDefaults.lyricsFontNameEn
        }
        set {
            withMutation(keyPath: \.fullscreenLyricsFontNameEn) {
                UserDefaults.standard.set(newValue, forKey: FullscreenLyricsKeys.fontNameEn)
            }
            markFullscreenLyricsTypographyDidChange()
        }
    }

    /// Fullscreen translation font name.
    public var fullscreenLyricsTranslationFontName: String {
        get {
            access(keyPath: \.fullscreenLyricsTranslationFontName)
            return UserDefaults.standard.string(forKey: FullscreenLyricsKeys.translationFontName)
                ?? FullscreenDefaults.lyricsTranslationFontName
        }
        set {
            withMutation(keyPath: \.fullscreenLyricsTranslationFontName) {
                UserDefaults.standard.set(
                    newValue,
                    forKey: FullscreenLyricsKeys.translationFontName
                )
            }
            markFullscreenLyricsTypographyDidChange()
        }
    }

    /// Fullscreen main lyrics font weight.
    public var fullscreenLyricsFontWeight: Int {
        get {
            access(keyPath: \.fullscreenLyricsFontWeight)
            return (UserDefaults.standard.object(forKey: FullscreenLyricsKeys.fontWeight) as? NSNumber)?
                .intValue ?? FullscreenDefaults.lyricsFontWeight
        }
        set {
            withMutation(keyPath: \.fullscreenLyricsFontWeight) {
                UserDefaults.standard.set(newValue, forKey: FullscreenLyricsKeys.fontWeight)
            }
            markFullscreenLyricsTypographyDidChange()
        }
    }

    /// Fullscreen translation font weight.
    public var fullscreenLyricsTranslationFontWeight: Int {
        get {
            access(keyPath: \.fullscreenLyricsTranslationFontWeight)
            return (UserDefaults.standard.object(
                forKey: FullscreenLyricsKeys.translationFontWeight) as? NSNumber)?
                .intValue ?? FullscreenDefaults.lyricsTranslationFontWeight
        }
        set {
            withMutation(keyPath: \.fullscreenLyricsTranslationFontWeight) {
                UserDefaults.standard.set(
                    newValue,
                    forKey: FullscreenLyricsKeys.translationFontWeight
                )
            }
            markFullscreenLyricsTypographyDidChange()
        }
    }

    /// Fullscreen main lyrics font size.
    public var fullscreenLyricsFontSize: Double {
        get {
            access(keyPath: \.fullscreenLyricsFontSize)
            return (UserDefaults.standard.object(forKey: FullscreenLyricsKeys.fontSize) as? NSNumber)?
                .doubleValue ?? FullscreenDefaults.lyricsFontSize
        }
        set {
            withMutation(keyPath: \.fullscreenLyricsFontSize) {
                UserDefaults.standard.set(newValue, forKey: FullscreenLyricsKeys.fontSize)
            }
            markFullscreenLyricsTypographyDidChange()
        }
    }

    /// Fullscreen translation lyrics font size.
    public var fullscreenLyricsTranslationFontSize: Double {
        get {
            access(keyPath: \.fullscreenLyricsTranslationFontSize)
            return (UserDefaults.standard.object(
                forKey: FullscreenLyricsKeys.translationFontSize) as? NSNumber)?
                .doubleValue ?? FullscreenDefaults.lyricsTranslationFontSize
        }
        set {
            withMutation(keyPath: \.fullscreenLyricsTranslationFontSize) {
                UserDefaults.standard.set(
                    newValue,
                    forKey: FullscreenLyricsKeys.translationFontSize
                )
            }
            markFullscreenLyricsTypographyDidChange()
        }
    }

    /// Removes fullscreen-only lyrics typography overrides and falls back to the inherited defaults.
    func resetFullscreenLyricsTypographyOverrides() {
        withMutation(keyPath: \.fullscreenLyricsFontNameZh) {
            UserDefaults.standard.removeObject(forKey: FullscreenLyricsKeys.fontNameZh)
        }
        withMutation(keyPath: \.fullscreenLyricsFontNameEn) {
            UserDefaults.standard.removeObject(forKey: FullscreenLyricsKeys.fontNameEn)
        }
        withMutation(keyPath: \.fullscreenLyricsTranslationFontName) {
            UserDefaults.standard.removeObject(forKey: FullscreenLyricsKeys.translationFontName)
        }
        withMutation(keyPath: \.fullscreenLyricsFontWeight) {
            UserDefaults.standard.removeObject(forKey: FullscreenLyricsKeys.fontWeight)
        }
        withMutation(keyPath: \.fullscreenLyricsTranslationFontWeight) {
            UserDefaults.standard.removeObject(forKey: FullscreenLyricsKeys.translationFontWeight)
        }
        withMutation(keyPath: \.fullscreenLyricsFontSize) {
            UserDefaults.standard.removeObject(forKey: FullscreenLyricsKeys.fontSize)
        }
        withMutation(keyPath: \.fullscreenLyricsTranslationFontSize) {
            UserDefaults.standard.removeObject(forKey: FullscreenLyricsKeys.translationFontSize)
        }
        markFullscreenLyricsTypographyDidChange()
    }

    private func migrateLegacyLyricsTypographyDefaults() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: FullscreenLyricsKeys.fontDefaultsMigration) else {
            return
        }

        func migrate(_ key: String, to newValue: String) {
            guard defaults.string(forKey: key) == LyricsFontDefaults.legacySystemDefault else {
                return
            }
            defaults.set(newValue, forKey: key)
        }

        migrate("lyricsFontName", to: LyricsFontDefaults.english)
        migrate("lyricsFontNameZh", to: LyricsFontDefaults.chinese)
        migrate("lyricsFontNameEn", to: LyricsFontDefaults.english)
        migrate("lyricsTranslationFontName", to: LyricsFontDefaults.translation)
        migrate(FullscreenLyricsKeys.fontNameZh, to: LyricsFontDefaults.chinese)
        migrate(FullscreenLyricsKeys.fontNameEn, to: LyricsFontDefaults.english)
        migrate(FullscreenLyricsKeys.translationFontName, to: LyricsFontDefaults.translation)

        defaults.set(true, forKey: FullscreenLyricsKeys.fontDefaultsMigration)
    }

    // MARK: - Private Init

    private init() {
        // Legacy migration from old `appearance` key.
        if UserDefaults.standard.object(forKey: "followSystemAppearance") == nil,
            let saved = UserDefaults.standard.string(forKey: "appearance"),
            let mode = AppearanceMode(rawValue: saved)
        {
            switch mode {
            case .system:
                followSystemAppearance = true
            case .light:
                followSystemAppearance = false
                manualAppearance = .light
            case .dark:
                followSystemAppearance = false
                manualAppearance = .dark
            }
        }

        // Migrate old default accent (#FFC878) to new desaturated default (#E6C799).
        // Only fires when the stored value exactly matches the previous default,
        // so users who somehow set a custom value are left alone.
        if UserDefaults.standard.string(forKey: "accentColorHex") == "#FFC878" {
            UserDefaults.standard.set("#E6C799", forKey: "accentColorHex")
        }

        // Migrate old default fullscreen lyric font size (50.0) to new default (53.0).
        if let storedFontSize = UserDefaults.standard.object(forKey: FullscreenLyricsKeys.fontSize) as? NSNumber,
           storedFontSize.doubleValue == 50.0 {
            UserDefaults.standard.set(53.0, forKey: FullscreenLyricsKeys.fontSize)
        }

        migrateLegacyLyricsTypographyDefaults()
        migratePublicReleaseLyricSpringDefaults()
        seedDefaultFullscreenLyricsTypographyProfilesIfNeeded()

        // A missing value means this is a new install (or an older install
        // that predates the switch). Keep an explicit user-off choice intact.
        if UserDefaults.standard.object(forKey: FullscreenLyricsKeys.perSkinTypographyEnabled) == nil {
            UserDefaults.standard.set(true, forKey: FullscreenLyricsKeys.perSkinTypographyEnabled)
        }
    }

    // MARK: - Computed Properties

    public var colorScheme: ColorScheme? {
        followSystemAppearance ? nil : (manualAppearance == .dark ? .dark : .light)
    }

    public var resolvedColorScheme: ColorScheme {
        if followSystemAppearance {
            let isDark: Bool
            if let window = NSApp.windows.first(where: { $0.isVisible && !Self.isMenuBarSystemWindow($0) }),
               let match = window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) {
                isDark = match == .darkAqua
            } else {
                isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            }
            return isDark ? .dark : .light
        } else {
            return manualAppearance == .dark ? .dark : .light
        }
    }

    /// Explicit NSAppearance to apply to Muci's own app windows when manual Light/Dark
    /// mode is selected, or `nil` when following the macOS system appearance.
    var preferredAppWindowAppearance: NSAppearance? {
        guard !followSystemAppearance else { return nil }
        let appearanceName: NSAppearance.Name = manualAppearance == .dark ? .darkAqua : .aqua
        return NSAppearance(named: appearanceName)
    }

    /// Identifies system-owned menu bar windows (`NSStatusBarWindow`, menu bar `NSPopover`,
    /// and transient menu windows) that must follow macOS's wallpaper-driven menu bar
    /// appearance rather than Muci's manual in-app Light/Dark setting.
    @MainActor
    static func isMenuBarSystemWindow(_ window: NSWindow) -> Bool {
        if surroundings.isMenuBarWindow(window) {
            return true
        }
        let className = NSStringFromClass(type(of: window))
        if className.contains("StatusBar") || className.contains("MenuWindow") {
            return true
        }
        return window.level.rawValue >= NSWindow.Level.popUpMenu.rawValue
    }

    @MainActor
    public func applyAppearance(to window: NSWindow) {
        guard !Self.isMenuBarSystemWindow(window) else { return }
        let target = preferredAppWindowAppearance
        if window.appearance?.name != target?.name {
            window.appearance = target
        }
    }

    @MainActor
    public func applyAppearanceToAppAndWindows() {
        // Keep NSApp.appearance = nil so macOS's wallpaper-driven menu bar appearance
        // (NSStatusBarWindow) and system menus are never polluted by Muci's manual
        // Light/Dark mode. Apply manual overrides strictly to Muci's own app windows.
        NSApp.appearance = nil
        let targetAppearance = preferredAppWindowAppearance
        for window in NSApp.windows where !Self.isMenuBarSystemWindow(window) {
            window.appearance = targetAppearance
        }

        let targetScheme = resolvedColorScheme
        Self.surroundings.appearanceApplied(targetScheme)
    }

    public var accentColor: Color {
        Color(hex: accentColorHex) ?? .accentColor
    }

    // MARK: - Migrations

    // NOTE: Legacy bgMeter* / bgLow* / bgKick* migration removed.
    // The remaining actively-used background parameters are:
    // bgKickToBrightnessMix, bgKickDisplaceAmount, bgKickScaleAmount, bgQuietSuppressionMode.
}

// MARK: - Color Extension

extension Color {
    public init?(hex: String) {
        var hexSanitized = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        hexSanitized = hexSanitized.replacingOccurrences(of: "#", with: "")

        var rgb: UInt64 = 0
        guard Scanner(string: hexSanitized).scanHexInt64(&rgb) else {
            return nil
        }

        let r = Double((rgb & 0xFF0000) >> 16) / 255.0
        let g = Double((rgb & 0x00FF00) >> 8) / 255.0
        let b = Double(rgb & 0x0000FF) / 255.0

        self.init(red: r, green: g, blue: b)
    }
}
