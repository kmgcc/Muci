//
//  ExternalPlaybackSource.swift
//  myPlayer2
//
//  User preference and runtime presentation model for System Now Playing sources.
//

import Foundation

public struct ExternalPlaybackSourcePreference: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var bundleIdentifier: String
    public var displayName: String
    public var isDisabled: Bool
    public var isPinned: Bool

    public init(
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

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        bundleIdentifier = try container.decode(String.self, forKey: .bundleIdentifier)
        displayName = try container.decode(String.self, forKey: .displayName)
        isDisabled = try container.decode(Bool.self, forKey: .isDisabled)
        let decodedPinned = try container.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        isPinned = isDisabled ? false : decodedPinned
    }
}

public enum ExternalPlaybackSourcePlaybackState: String, Codable, Equatable, Sendable {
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

public struct ExternalPlaybackSourceSnapshot: Equatable, Identifiable, Sendable {
    public var id: String
    public var bundleIdentifier: String
    public var displayName: String
    public var isDisabled: Bool
    public var isPinned: Bool
    public var playbackState: ExternalPlaybackSourcePlaybackState
    public var isCurrent: Bool
    public var lastDetectedAt: Date?
    public var lastActiveAt: Date?

    public nonisolated init(
        id: String,
        bundleIdentifier: String,
        displayName: String,
        isDisabled: Bool,
        isPinned: Bool,
        playbackState: ExternalPlaybackSourcePlaybackState,
        isCurrent: Bool,
        lastDetectedAt: Date? = nil,
        lastActiveAt: Date? = nil
    ) {
        self.id = id
        self.bundleIdentifier = bundleIdentifier
        self.displayName = displayName
        self.isDisabled = isDisabled
        self.isPinned = isPinned
        self.playbackState = playbackState
        self.isCurrent = isCurrent
        self.lastDetectedAt = lastDetectedAt
        self.lastActiveAt = lastActiveAt
    }
}

extension Notification.Name {
    public static let externalPlaybackSourcePreferencesDidChange =
        Notification.Name("externalPlaybackSourcePreferencesDidChange")
}
