//
//  TrackMediaLocator.swift
//  myPlayer2
//
//  Where a song's audio is: inside the library, in a folder the listener
//  added, or on a server.
//

import Foundation
import PluginKit

public nonisolated enum LocalTrackStorageKind: Sendable {
    case managed
    case referenced
}

public nonisolated enum TrackMediaLocator: Sendable, Equatable {
    case managed(libraryRelativePath: String)
    case referenced(ReferencedFileLocator)
    case remote(RemoteTrackID)

    public var isRemote: Bool {
        if case .remote = self { true } else { false }
    }

    /// `nil` for a song without a file of its own on this Mac.
    public var storageKind: LocalTrackStorageKind? {
        switch self {
        case .managed: return .managed
        case .referenced: return .referenced
        case .remote: return nil
        }
    }

    public var referencedFile: ReferencedFileLocator? {
        guard case let .referenced(locator) = self else { return nil }
        return locator
    }

    public static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("~") else { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        return !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." })
    }
}
