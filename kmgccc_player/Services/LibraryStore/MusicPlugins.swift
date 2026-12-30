//
//  MusicPlugins.swift
//  kmgccc_player
//
//  The plugins that are installed, which of them are on, and the kinds of
//  music sources a library can take songs from.
//

import Foundation
import MusicSources
import Observation
import PluginKit

/// Whether songs can come from music servers. Until that is finished, only the
/// "Muci Dev sources" App offers it; every other one works with local files.
nonisolated enum MusicServers {
    static let areOffered = Bundle.main.bundleIdentifier == "kmgccc.player.dev.sources"
}

/// A kind of music source, as offered wherever one is added.
nonisolated struct MusicSourceType: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let description: SourceDescription

    /// Files and folders of this Mac: read by Muci itself.
    static let localFiles = MusicSourceType(
        id: "local-files", name: "本地文件",
        description: SourceDescription(place: .local, symbol: "folder", summary: "这台 Mac 上的歌曲与文件夹"))

    var isLocalFiles: Bool { id == Self.localFiles.id }
}

extension SourceDescription.Place {
    var title: String {
        switch self {
        case .local: "本地"
        case .cloud: "云端"
        }
    }
}

@MainActor
@Observable
final class MusicPlugins {
    static let shared = MusicPlugins(installed: MusicServers.areOffered ? BuiltInPlugins.all : [])
    nonisolated static let disabledKey = "plugins.disabled"

    let installed: [any MuciPlugin]
    private(set) var disabled: Set<String>
    @ObservationIgnored private let defaults: UserDefaults

    init(installed: [any MuciPlugin] = BuiltInPlugins.all, defaults: UserDefaults = .standard) {
        self.installed = installed
        self.defaults = defaults
        disabled = Set(defaults.stringArray(forKey: Self.disabledKey) ?? [])
    }

    func descriptor(_ id: String) -> PluginDescriptor? { installed.first { $0.descriptor.id == id }?.descriptor }

    func isEnabled(_ id: String) -> Bool { !disabled.contains(id) }

    /// Nil when it is not installed or turned off.
    func enabled(_ id: String) -> (any MuciPlugin)? {
        isEnabled(id) ? installed.first { $0.descriptor.id == id } : nil
    }

    func setEnabled(_ isEnabled: Bool, for id: String) {
        if isEnabled { disabled.remove(id) } else { disabled.insert(id) }
        defaults.set(disabled.sorted(), forKey: Self.disabledKey)
    }

    /// Every kind of source that can be added now. Plugins without songs of
    /// their own, such as one for lyrics, are not among them.
    var sourceTypes: [MusicSourceType] {
        let offered = installed.compactMap { plugin -> MusicSourceType? in
            let descriptor = plugin.descriptor
            guard isEnabled(descriptor.id), let source = descriptor.source else { return nil }
            return MusicSourceType(id: descriptor.id, name: descriptor.name, description: source)
        }
        return [.localFiles] + offered
    }
}
