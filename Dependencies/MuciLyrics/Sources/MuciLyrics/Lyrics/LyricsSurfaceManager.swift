//
//  LyricsSurfaceManager.swift
//  myPlayer2
//
//  kmgccc_player - Coordinates the native lyrics surfaces.
//

import Foundation
import MelismaKit
import MuciFoundation
import MuciModels
import MuciTheme

/// Coordinates the app-owned lyric surfaces while keeping MelismaKit as the
/// only lyrics renderer. The manager retains playback/configuration snapshots
/// so a lazily-created fullscreen or preview surface can be initialized from
/// the same state without a second rendering backend.
@MainActor
public final class LyricsSurfaceManager {

    private struct PlaybackSnapshot {
        var trackID: UUID?
        var lyricsTTML: String
        var lyricsHash: String
        var currentTime: Double
        var isPlaying: Bool

        static let empty = PlaybackSnapshot(
            trackID: nil,
            lyricsTTML: "",
            lyricsHash: LyricsSurfaceManager.hashLyrics(""),
            currentTime: 0,
            isPlaying: false
        )
    }

    private struct SurfaceSnapshot {
        var configJSON: String?
        var configTrackID: UUID?
        var isConfigTrackGuarded: Bool
        var themeOverridePalette: ThemePalette?
        var lyricsPaletteOverride: LyricsPalette?
        var themeOverrideTrackID: UUID?
        var isThemeOverrideTrackGuarded: Bool

        init(
            configJSON: String? = nil,
            configTrackID: UUID? = nil,
            isConfigTrackGuarded: Bool = false,
            themeOverridePalette: ThemePalette? = nil,
            lyricsPaletteOverride: LyricsPalette? = nil,
            themeOverrideTrackID: UUID? = nil,
            isThemeOverrideTrackGuarded: Bool = false
        ) {
            self.configJSON = configJSON
            self.configTrackID = configTrackID
            self.isConfigTrackGuarded = isConfigTrackGuarded
            self.themeOverridePalette = themeOverridePalette
            self.lyricsPaletteOverride = lyricsPaletteOverride
            self.themeOverrideTrackID = themeOverrideTrackID
            self.isThemeOverrideTrackGuarded = isThemeOverrideTrackGuarded
        }
    }

    public static let shared = LyricsSurfaceManager()

    private var activeRoles: Set<LyricsSurfaceRole> = []
    private var currentPlaybackSnapshot: PlaybackSnapshot = .empty
    private var isPlaybackTimePreviewActive = false
    private var surfaceSnapshots: [LyricsSurfaceRole: SurfaceSnapshot] = [:]
    private var baseThemePalette: ThemePalette?

    public var currentPlaybackTime: Double { currentPlaybackSnapshot.currentTime }
    /// Whether the current track's lyric document has content, for local and
    /// external playback alike.
    public var hasPlaybackLyrics: Bool { !currentPlaybackSnapshot.lyricsTTML.isEmpty }

    public enum TargetMode {
        case main
        case fullscreen
    }
    public private(set) var targetMode: TargetMode = .main

    public enum CurrentMode {
        case none
        case main
        case fullscreen
    }
    public private(set) var currentMode: CurrentMode = .none

    private(set) var switchGeneration = 0

    public enum SwitchState {
        case idle
        case active
    }
    public private(set) var switchState: SwitchState = .idle

    private init() {}

    public var activeSurfaceDescription: String {
        guard !activeRoles.isEmpty else { return "none" }
        return activeRoles.map(\.rawValue).sorted().joined(separator: ",")
    }

    // MARK: - Surface visibility

    public func requestMode(_ mode: TargetMode, onComplete: ((TargetMode, Int) -> Void)? = nil) {
        let desiredMode: CurrentMode = mode == .main ? .main : .fullscreen
        guard targetMode != mode || currentMode != desiredMode || switchState != .idle else {
            return
        }

        switchGeneration += 1
        targetMode = mode
        currentMode = desiredMode
        switchState = .active

        switch mode {
        case .main:
            activeRoles.insert(.main)
            activeRoles.remove(.fullscreen)
            NativeLyricsSurfaceManager.shared.activate(role: .main)
            NativeLyricsSurfaceManager.shared.deactivate(role: .fullscreen)
        case .fullscreen:
            activeRoles.insert(.fullscreen)
            activeRoles.remove(.main)
            NativeLyricsSurfaceManager.shared.activate(role: .fullscreen)
            NativeLyricsSurfaceManager.shared.deactivate(role: .main)
        }

        switchState = .idle
        onComplete?(mode, switchGeneration)
    }

    public func reportMainVisible(_ visible: Bool) {
        if visible {
            guard targetMode != .fullscreen || currentMode != .fullscreen else { return }
            targetMode = .main
            currentMode = .main
            switchState = .idle
            activeRoles.insert(.main)
            activeRoles.remove(.fullscreen)
            NativeLyricsSurfaceManager.shared.activate(role: .main)
            NativeLyricsSurfaceManager.shared.deactivate(role: .fullscreen)
        } else {
            activeRoles.remove(.main)
            NativeLyricsSurfaceManager.shared.deactivate(role: .main)
        }
    }

    public func reportFullscreenVisible(_ visible: Bool) {
        if visible {
            targetMode = .fullscreen
            currentMode = .fullscreen
            switchState = .idle
            activeRoles.insert(.fullscreen)
            activeRoles.remove(.main)
            NativeLyricsSurfaceManager.shared.activate(role: .fullscreen)
            NativeLyricsSurfaceManager.shared.deactivate(role: .main)
        } else {
            activeRoles.remove(.fullscreen)
            NativeLyricsSurfaceManager.shared.deactivate(role: .fullscreen)
            if targetMode == .fullscreen {
                requestMode(.main)
            }
        }
    }

    var isFullscreenActive: Bool { currentMode == .fullscreen }

    public func hasReadySurface(for role: LyricsSurfaceRole) -> Bool {
        NativeLyricsSurfaceManager.shared.existingSurface(for: role)?.isReady == true
    }

    public func activate(role: LyricsSurfaceRole) {
        activeRoles.insert(role)
        NativeLyricsSurfaceManager.shared.activate(role: role)
    }

    public func deactivate(role: LyricsSurfaceRole) {
        activeRoles.remove(role)
        NativeLyricsSurfaceManager.shared.deactivate(role: role)
    }

    /// Kept as named lifecycle hooks for the fullscreen coordinator. Native
    /// surfaces are paused/deactivated here; no legacy renderer is created.
    func teardownMainStore() {
        deactivate(role: .main)
    }

    func teardownFullscreenStores() {
        deactivate(role: .fullscreen)
    }

    // MARK: - Playback and configuration

    func applyTrack(
        trackID: UUID? = nil,
        ttml: String?,
        currentTime: Double,
        isPlaying: Bool,
        mediaDuration: Double? = nil,
        forceLyricsReload: Bool = false
    ) {
        updatePlaybackSnapshot(
            trackID: trackID,
            lyricsTTML: ttml ?? "",
            currentTime: currentTime,
            isPlaying: isPlaying,
            mediaDuration: mediaDuration,
            forceLyricsReload: forceLyricsReload
        )
    }

    public func applyTheme(_ palette: ThemePalette) {
        baseThemePalette = palette
        var roleOverrides: [LyricsSurfaceRole: NativeLyricsSurfaceManager.ThemeOverride] = [:]
        // Resolve the track guards before publishing any configuration. A
        // fullscreen role must never briefly receive the global colors before
        // its skin palette and line-timing colors are restored.
        for (role, snapshot) in surfaceSnapshots {
            let trackMatches = !snapshot.isThemeOverrideTrackGuarded
                || snapshot.themeOverrideTrackID == currentPlaybackSnapshot.trackID
            guard trackMatches else { continue }

            let configMatches = !snapshot.isConfigTrackGuarded
                || snapshot.configTrackID == currentPlaybackSnapshot.trackID
            roleOverrides[role] = .init(
                palette: snapshot.themeOverridePalette,
                lyricsPalette: snapshot.lyricsPaletteOverride,
                configJSON: configMatches ? snapshot.configJSON : nil
            )
        }
        NativeLyricsSurfaceManager.shared.applyTheme(palette, roleOverrides: roleOverrides)
    }

    public func updatePlaybackSnapshot(
        trackID: UUID?,
        lyricsTTML: String,
        currentTime: Double,
        isPlaying: Bool,
        mediaDuration: Double? = nil,
        forceLyricsReload: Bool = false
    ) {
        let normalizedTime = currentTime.isFinite ? max(0, currentTime) : currentPlaybackSnapshot.currentTime
        let lyricsHash = Self.hashLyrics(lyricsTTML)
        let previous = currentPlaybackSnapshot
        currentPlaybackSnapshot = PlaybackSnapshot(
            trackID: trackID,
            lyricsTTML: lyricsTTML,
            lyricsHash: lyricsHash,
            currentTime: normalizedTime,
            isPlaying: isPlaying
        )
        NativeLyricsSurfaceManager.shared.updatePlaybackSnapshot(
            trackID: trackID,
            lyricsTTML: lyricsTTML,
            currentTime: normalizedTime,
            isPlaying: isPlaying,
            mediaDuration: mediaDuration,
            forceLyricsReload: forceLyricsReload
        )
        currentPlaybackSnapshot.currentTime = NativeLyricsSurfaceManager.shared.currentPlaybackTime

        if previous.trackID != trackID || previous.lyricsHash != lyricsHash {
            Log.debug(
                "LyricsSurfaceManager: snapshot track=\(trackID?.uuidString.prefix(8) ?? "nil"), lyricsLen=\(lyricsTTML.count), playing=\(isPlaying)",
                category: .lyrics
            )
        }
    }

    public func updatePlaybackTime(_ currentTime: Double, force: Bool = false) {
        guard currentTime.isFinite, !isPlaybackTimePreviewActive else { return }
        // Carry the transport's play state with every time sample. A surface
        // that was woken by another path must not keep its own clock running
        // while the transport is paused.
        NativeLyricsSurfaceManager.shared.updatePlaybackTime(
            currentTime,
            force: force,
            playing: currentPlaybackSnapshot.isPlaying
        )
        currentPlaybackSnapshot.currentTime = NativeLyricsSurfaceManager.shared.currentPlaybackTime
    }

    public func updatePlayingState(_ isPlaying: Bool, at transportTime: Double? = nil) {
        currentPlaybackSnapshot.isPlaying = isPlaying
        guard !isPlaybackTimePreviewActive else { return }
        NativeLyricsSurfaceManager.shared.updatePlayingState(isPlaying, at: transportTime)
        currentPlaybackSnapshot.currentTime = NativeLyricsSurfaceManager.shared.currentPlaybackTime
    }

    public func beginPlaybackTimePreview(at time: Double, isPlaying: Bool) {
        guard time.isFinite else { return }
        let normalized = max(0, time)
        isPlaybackTimePreviewActive = true
        currentPlaybackSnapshot.currentTime = normalized
        currentPlaybackSnapshot.isPlaying = isPlaying
        NativeLyricsSurfaceManager.shared.updatePlayingState(false)
        NativeLyricsSurfaceManager.shared.updatePlaybackTime(normalized, force: true, motion: .preview)
    }

    public func updatePlaybackTimePreview(_ time: Double) {
        guard time.isFinite else { return }
        guard isPlaybackTimePreviewActive else {
            updatePlaybackTime(time, force: true)
            return
        }
        let normalized = max(0, time)
        currentPlaybackSnapshot.currentTime = normalized
        NativeLyricsSurfaceManager.shared.updatePlaybackTime(normalized, force: true, motion: .preview)
    }

    public func endPlaybackTimePreview(at time: Double, isPlaying: Bool) {
        guard time.isFinite else { return }
        let normalized = max(0, time)
        isPlaybackTimePreviewActive = false
        currentPlaybackSnapshot.currentTime = normalized
        currentPlaybackSnapshot.isPlaying = isPlaying
        NativeLyricsSurfaceManager.shared.updatePlaybackTime(normalized, force: true, motion: .preview)
        NativeLyricsSurfaceManager.shared.updatePlayingState(isPlaying)
    }

    func updateSurfaceConfigSnapshot(
        _ json: String,
        for role: LyricsSurfaceRole,
        trackID: UUID? = nil,
        trackGuarded: Bool = false
    ) {
        var snapshot = surfaceSnapshots[role] ?? SurfaceSnapshot()
        snapshot.configJSON = json
        snapshot.configTrackID = trackID
        snapshot.isConfigTrackGuarded = trackGuarded
        surfaceSnapshots[role] = snapshot
    }

    public func updateThemeOverrideSnapshot(
        _ palette: ThemePalette?,
        for role: LyricsSurfaceRole,
        trackID: UUID? = nil,
        trackGuarded: Bool = false
    ) {
        var snapshot = surfaceSnapshots[role] ?? SurfaceSnapshot()
        if palette == nil, snapshot.themeOverridePalette != nil || snapshot.lyricsPaletteOverride != nil {
            // The saved skin config also carries its colors. Once the skin
            // override is cleared, replaying that config would restore them.
            snapshot.configJSON = nil
            snapshot.configTrackID = nil
            snapshot.isConfigTrackGuarded = false
            snapshot.lyricsPaletteOverride = nil
        }
        snapshot.themeOverridePalette = palette
        snapshot.themeOverrideTrackID = trackID
        snapshot.isThemeOverrideTrackGuarded = trackGuarded
        surfaceSnapshots[role] = snapshot
    }

    /// Stores only the theme-owned `LyricsPalette` slice so a later global
    /// theme notification refreshes colors without reverting same-track
    /// typography, timing offset, or render quality edits.
    public func updateLyricsPaletteOverrideSnapshot(
        _ lyricsPalette: LyricsPalette?,
        for role: LyricsSurfaceRole,
        trackID: UUID? = nil,
        trackGuarded: Bool = false
    ) {
        var snapshot = surfaceSnapshots[role] ?? SurfaceSnapshot()
        snapshot.lyricsPaletteOverride = lyricsPalette
        snapshot.themeOverrideTrackID = trackID
        snapshot.isThemeOverrideTrackGuarded = trackGuarded
        if lyricsPalette == nil {
            snapshot.themeOverridePalette = nil
            snapshot.configJSON = nil
            snapshot.configTrackID = nil
            snapshot.isConfigTrackGuarded = false
        }
        surfaceSnapshots[role] = snapshot
    }

    func shutdownAll() {
        NativeLyricsSurfaceManager.shared.shutdownAll()
        activeRoles.removeAll()
        currentPlaybackSnapshot = .empty
        isPlaybackTimePreviewActive = false
        surfaceSnapshots.removeAll()
        baseThemePalette = nil
        targetMode = .main
        currentMode = .none
        switchGeneration = 0
        switchState = .idle
    }
}
extension LyricsSurfaceManager {
    private static func hashLyrics(_ text: String) -> String {
        var hash: UInt64 = 1469598103934665603
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return String(hash, radix: 16)
    }

    func isActive(_ role: LyricsSurfaceRole) -> Bool {
        activeRoles.contains(role) || NativeLyricsSurfaceManager.shared.isActive(role)
    }
}
