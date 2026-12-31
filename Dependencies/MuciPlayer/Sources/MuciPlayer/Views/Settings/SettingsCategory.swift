//
//  SettingsCategory.swift
//  myPlayer2
//
//  kmgccc_player - Settings Sidebar Category Definition
//

import SwiftUI

/// Settings sidebar navigation categories.
public nonisolated enum SettingsCategory: String, CaseIterable, Identifiable, Sendable {
    case general
    case appearance
    case nowPlaying
    case fullscreen
    case menuBar
    case audio
    case externalPlayback
    case library
    case plugins
    case data
    case automation
    case about

    public var id: String { rawValue }

    /// Shows or changes what belongs to the open library and its player.
    public var isOffered: Bool { self != .plugins || MusicServers.areOffered }

    public var needsLibrary: Bool {
        switch self {
        case .nowPlaying, .fullscreen, .externalPlayback, .library, .data: true
        case .general, .appearance, .menuBar, .audio, .plugins, .automation, .about: false
        }
    }

    public var title: LocalizedStringKey {
        switch self {
        case .general: return "通用"
        case .appearance: return "外观"
        case .nowPlaying: return "settings.section.now_playing"
        case .fullscreen: return "全屏播放"
        case .menuBar: return "菜单栏"
        case .audio: return "音频"
        case .externalPlayback: return "外部播放"
        case .library: return "资料库"
        case .plugins: return "插件"
        case .data: return "存储与维护"
        case .automation: return "自动化与智能"
        case .about: return "settings.section.about"
        }
    }

    public var systemImage: String {
        switch self {
        case .general: return "gearshape"
        case .appearance: return "paintpalette"
        case .nowPlaying: return "macwindow"
        case .fullscreen: return "arrow.up.left.and.arrow.down.right"
        case .menuBar: return "menubar.rectangle"
        case .audio: return "waveform"
        case .externalPlayback: return "music.note.tv"
        case .library: return "music.note.house"
        case .plugins: return "puzzlepiece.extension"
        case .data: return "externaldrive"
        case .automation: return "sparkles.rectangle.stack"
        case .about: return "info.circle"
        }
    }
}
