//
//  AudioVisualizationPreferences.swift
//  myPlayer2
//

import Foundation
import Observation

public enum AudioVisualizationKind: String, CaseIterable, Identifiable, Codable {
    case off
    case spectrum
    case led

    public var id: String { rawValue }

    var displayName: String {
        switch self {
        case .off: return "关闭"
        case .spectrum: return "频谱"
        case .led: return "LED"
        }
    }
}

public enum AudioVisualizationPlacement: String, Codable {
    case off
    case skinSpectrum
    case skinLED
    case miniPlayerSpectrum
    case miniPlayerLED

    var skinKind: AudioVisualizationKind {
        switch self {
        case .skinSpectrum: return .spectrum
        case .skinLED: return .led
        case .off, .miniPlayerSpectrum, .miniPlayerLED: return .off
        }
    }

    public var miniPlayerKind: AudioVisualizationKind {
        switch self {
        case .miniPlayerSpectrum: return .spectrum
        case .miniPlayerLED: return .led
        case .off, .skinSpectrum, .skinLED: return .off
        }
    }

    static func skin(_ kind: AudioVisualizationKind) -> Self {
        switch kind {
        case .off: return .off
        case .spectrum: return .skinSpectrum
        case .led: return .skinLED
        }
    }

    static func miniPlayer(_ kind: AudioVisualizationKind) -> Self {
        switch kind {
        case .off: return .off
        case .spectrum: return .miniPlayerSpectrum
        case .led: return .miniPlayerLED
        }
    }
}

/// Number of capsules in the in-skin spectrum. One setting shared by every skin
/// (the Mini Player sizes its own spectrum from the available width).
enum SkinSpectrumBandCount {
    static let storageKey = "skin.spectrumBandCount"
    static let range = 6...15
    static let defaultValue = 9

    static func clamped(_ value: Int) -> Int {
        min(max(value, range.lowerBound), range.upperBound)
    }
}

public enum AudioVisualizationScope: String {
    case fullscreen
    case window
}

@Observable
@MainActor
public final class AudioVisualizationPreferences {
    public static let shared = AudioVisualizationPreferences()

    private enum Keys {
        static let defaultsMigration = "audioVisualizationDefaultsMigrated_v2"
    }

    public private(set) var revision = 0
    private let defaults = UserDefaults.standard

    private init() {
        migrateDefaultSelectionsIfNeeded()
    }

    public func selection(for skinID: String, scope: AudioVisualizationScope) -> AudioVisualizationPlacement {
        _ = revision
        let key = preferenceKey(for: skinID, scope: scope)
        if let raw = defaults.string(forKey: key),
           let selection = AudioVisualizationPlacement(rawValue: raw) {
            return selection
        }

        let selection = migratedSelection(for: skinID, scope: scope)
        persist(selection, for: skinID, scope: scope, notify: false)
        return selection
    }

    /// Existing preset switches still write their historic @AppStorage key directly.
    /// Keep that compatibility input authoritative until those switches migrate.
    public func isSkinLEDEnabled(for skinID: String, scope: AudioVisualizationScope) -> Bool {
        if let legacy = SkinRegistry.registeredDescriptor(for: skinID)?.legacy {
            return defaults.string(forKey: legacy.visualizerKey(scope: scope)) == "led"
        }
        return selection(for: skinID, scope: scope).skinKind == .led
    }

    func setSkinKind(_ kind: AudioVisualizationKind, for skinID: String, scope: AudioVisualizationScope) {
        persist(.skin(kind), for: skinID, scope: scope, notify: true)
    }

    public func setMiniPlayerKind(_ kind: AudioVisualizationKind, for skinID: String, scope: AudioVisualizationScope) {
        persist(.miniPlayer(kind), for: skinID, scope: scope, notify: true)
    }

    public func synchronizeLegacyState(for skinID: String, scope: AudioVisualizationScope) {
        persist(selection(for: skinID, scope: scope), for: skinID, scope: scope, notify: false)
    }

    func migrateSelectionIfNeeded(
        _ selection: AudioVisualizationPlacement,
        for skinID: String,
        scope: AudioVisualizationScope
    ) {
        guard defaults.string(forKey: preferenceKey(for: skinID, scope: scope)) == nil else { return }
        persist(selection, for: skinID, scope: scope, notify: false)
    }

    private func persist(
        _ selection: AudioVisualizationPlacement,
        for skinID: String,
        scope: AudioVisualizationScope,
        notify: Bool
    ) {
        defaults.set(selection.rawValue, forKey: preferenceKey(for: skinID, scope: scope))
        defaults.set(selection.skinKind.rawValue, forKey: legacySkinKey(for: skinID, scope: scope))
        if scope == .fullscreen {
            defaults.set(selection.miniPlayerKind == .spectrum, forKey: "miniPlayerSpectrumEnabled")
        }
        if notify {
            revision &+= 1
            SkinSurroundings.current.selectionChanged()
        }
    }

    private func defaultSelection(
        for skinID: String,
        scope: AudioVisualizationScope
    ) -> AudioVisualizationPlacement {
        guard let audio = SkinRegistry.registeredDescriptor(for: skinID)?.audio else {
            return scope == .fullscreen ? .off : .miniPlayerSpectrum
        }
        return scope == .fullscreen ? audio.fullscreen : audio.window
    }

    private func previousDefaultSelection(
        for skinID: String,
        scope: AudioVisualizationScope
    ) -> AudioVisualizationPlacement {
        guard scope == .fullscreen else { return .miniPlayerSpectrum }
        return SkinRegistry.registeredDescriptor(for: skinID)?.legacy?.previousFullscreenVisualization ?? .skinLED
    }

    private func migrateDefaultSelectionsIfNeeded() {
        guard !defaults.bool(forKey: Keys.defaultsMigration) else { return }

        let skinIDs = SkinRegistry.skins.map(\.id)

        for scope in [AudioVisualizationScope.fullscreen, .window] {
            for skinID in skinIDs {
                let target = defaultSelection(for: skinID, scope: scope)
                let previous = previousDefaultSelection(for: skinID, scope: scope)
                let selectionKey = preferenceKey(for: skinID, scope: scope)

                if let raw = defaults.string(forKey: selectionKey),
                   let existing = AudioVisualizationPlacement(rawValue: raw),
                   existing == previous {
                    persist(target, for: skinID, scope: scope, notify: false)
                    continue
                }

                // Older installations may have only the legacy skin key. If
                // it still matches the old generated default, upgrade it;
                // otherwise leave the user's explicit legacy choice alone.
                guard defaults.string(forKey: selectionKey) == nil,
                      let raw = defaults.string(forKey: legacySkinKey(for: skinID, scope: scope)),
                      let legacyKind = AudioVisualizationKind(rawValue: raw),
                      legacyKind == previous.skinKind else {
                    continue
                }
                persist(target, for: skinID, scope: scope, notify: false)
            }
        }

        defaults.set(true, forKey: Keys.defaultsMigration)
    }

    private func migratedSelection(
        for skinID: String,
        scope: AudioVisualizationScope
    ) -> AudioVisualizationPlacement {
        let legacyKey = legacySkinKey(for: skinID, scope: scope)
        if defaults.object(forKey: legacyKey) != nil,
           let kind = AudioVisualizationKind(rawValue: defaults.string(forKey: legacyKey) ?? "off") {
            return .skin(kind)
        }

        return defaultSelection(for: skinID, scope: scope)
    }

    private func preferenceKey(for skinID: String, scope: AudioVisualizationScope) -> String {
        "audioVisualization.\(scope.rawValue).\(skinID).selection.v1"
    }

    private func legacySkinKey(for skinID: String, scope: AudioVisualizationScope) -> String {
        if let legacy = SkinRegistry.registeredDescriptor(for: skinID)?.legacy {
            return legacy.visualizerKey(scope: scope)
        }
        let suffix = scope == .fullscreen ? ".fullscreen.visualizerMode" : ".visualizerMode"
        return "skin.\(skinID)\(suffix)"
    }
}
