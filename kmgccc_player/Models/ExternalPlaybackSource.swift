//
//  ExternalPlaybackSource.swift
//  myPlayer2
//
//  User preference and runtime presentation model for System Now Playing sources.
//

import Foundation

struct ExternalPlaybackSourcePreference: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var bundleIdentifier: String
    var displayName: String
    var isDisabled: Bool
    var isPinned: Bool

    init(
        id: String,
        bundleIdentifier: String,
        displayName: String,
        isDisabled: Bool,
        isPinned: Bool = false
    ) {
        self.id = id
        self.bundleIdentifier = bundleIdentifier
        self.displayName = displayName
        self.isDisabled = isDisabled
        self.isPinned = isDisabled ? false : isPinned
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case bundleIdentifier
        case displayName
        case isDisabled
        case isPinned
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        bundleIdentifier = try container.decode(String.self, forKey: .bundleIdentifier)
        displayName = try container.decode(String.self, forKey: .displayName)
        isDisabled = try container.decode(Bool.self, forKey: .isDisabled)
        let decodedPinned = try container.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        isPinned = isDisabled ? false : decodedPinned
    }
}

enum ExternalPlaybackSourcePlaybackState: String, Codable, Equatable, Sendable {
    case playing
    case paused
    case idle
    case unknown

    var title: String {
        switch self {
        case .playing: return "播放中"
        case .paused: return "暂停"
        case .idle: return "空闲"
        case .unknown: return "未知"
        }
    }
}

struct ExternalPlaybackSourceSnapshot: Equatable, Identifiable, Sendable {
    var id: String
    var bundleIdentifier: String
    var displayName: String
    var isDisabled: Bool
    var isPinned: Bool
    var playbackState: ExternalPlaybackSourcePlaybackState
    var isCurrent: Bool
    var lastDetectedAt: Date?
    var lastActiveAt: Date?
}

extension Notification.Name {
    static let externalPlaybackSourcePreferencesDidChange =
        Notification.Name("externalPlaybackSourcePreferencesDidChange")
}
